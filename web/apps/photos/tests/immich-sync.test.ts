import {
    decryptBlobBytes,
    encryptBlob,
    encryptBox,
    generateBlobOrStreamKey,
    generateKey,
} from "ente-base/crypto";
import type { EnteFile } from "ente-media/file";
import { ImmichPeople } from "ente-new/photos/services/immich";
import { gunzip, gzip } from "ente-new/photos/utils/gzip";
import { afterEach, beforeEach, expect, test, vi } from "vitest";

// Use the actual Ente crypto and gzip formats, with only the network and
// IndexedDB replaced for the Node test environment.
vi.mock("ente-base/crypto", () => import("ente-base/crypto/libsodium"));
vi.mock("ente-base/http", async (importOriginal) => ({
    ...(await importOriginal<typeof import("ente-base/http")>()),
    authenticatedRequestHeaders: () => Promise.resolve({}),
}));
vi.mock("ente-base/origins", () => ({
    apiURL: (path: string, search: Record<string, string>) =>
        Promise.resolve(
            `https://example.invalid${path}?${new URLSearchParams(search)}`,
        ),
}));
vi.mock("ente-new/photos/services/account-keys", () => ({
    ensureMasterKeyFromSession: () => Promise.resolve(masterKey),
}));
const kv = new Map<string, unknown>();
vi.mock("ente-base/kv", () => ({
    getKV: (key: string) => Promise.resolve(kv.get(key)),
    getKVN: (key: string) => Promise.resolve(kv.get(key)),
    setKV: (key: string, value: unknown) => {
        kv.set(key, value);
        return Promise.resolve();
    },
}));

const sourceId = "6995e7cc-fa0c-40ea-baf9-d8c24ea6ecd4";
const file = (id: number) => ({ id }) as EnteFile;
const library = {
    collectionFiles: [file(1), file(2)],
    hiddenFileIDs: new Set<number>(),
    tempHiddenFileIDs: new Set<number>(),
    tempDeletedFileIDs: new Set<number>(),
    trashItems: [],
};
let masterKey: string;
let entityKey: string;
const fetchMock = vi.fn<typeof fetch>();
const workerRecord = async (fileIDs: number[], updatedAt: number) => {
    const data = {
        v: 1,
        kind: "person",
        sourceId,
        name: "",
        fileIDs,
        avatar: "",
        avatarMime: "",
    };
    const blob = await encryptBlob(await gzip(JSON.stringify(data)), entityKey);
    return {
        id: "worker",
        updatedAt,
        isDeleted: false,
        encryptedData: blob.encryptedData,
        header: blob.decryptionHeader,
    };
};

beforeEach(async () => {
    masterKey = await generateKey();
    entityKey = await generateBlobOrStreamKey();
    kv.clear();
    fetchMock.mockReset();
    vi.stubGlobal("fetch", fetchMock);
});
afterEach(() => vi.unstubAllGlobals());

test("a missing worker key never creates keys or replaces stock People", async () => {
    const store = new ImmichPeople(vi.fn());
    store.setLibrary(library);
    fetchMock.mockResolvedValue(new Response(null, { status: 404 }));
    await store.loadSaved();
    await store.pull();
    expect(store.snapshot).toBeUndefined();
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock.mock.calls[0]?.[0]).toBe(
        "https://example.invalid/user-entity/key?type=immich",
    );
    expect(fetchMock.mock.calls[0]?.[1]?.method).toBeUndefined();
    await expect(store.edit({ sourceId, name: "test" })).rejects.toThrow(
        "Missing user entity key",
    );
    expect(fetchMock.mock.calls.every(([, options]) => !options?.method)).toBe(
        true,
    );
    expect(kv.size).toBe(0);
});

test("pulls, edits and reloads the encrypted index offline, including tombstones", async () => {
    const onChanged = vi.fn();
    const store = new ImmichPeople(onChanged);
    const key = await encryptBox(entityKey, masterKey);
    const initial = await workerRecord([1], 11);
    fetchMock
        .mockResolvedValueOnce(
            Response.json({
                encryptedKey: key.encryptedData,
                header: key.nonce,
            }),
        )
        .mockResolvedValueOnce(Response.json({ diff: [initial] }))
        .mockResolvedValueOnce(Response.json({ diff: [] }));
    await store.pull();
    expect(store.snapshot).toBeUndefined();
    store.setLibrary(library);
    expect(store.snapshot?.people[0]).toMatchObject({
        fileIDs: [1],
        name: undefined,
    });
    expect(fetchMock.mock.calls[1]?.[0]).toContain("type=immich&sinceTime=0");
    expect(fetchMock.mock.calls[2]?.[0]).toContain("type=immich&sinceTime=11");
    expect(onChanged).toHaveBeenCalledOnce();

    const update = await workerRecord([1, 2], 13);
    const edit = {
        id: "client",
        updatedAt: 12,
        isDeleted: false,
        encryptedData: "",
        header: "",
    };
    fetchMock
        .mockImplementationOnce(async (input, options) => {
            expect(input).toContain("/user-entity/entity?");
            expect(options?.method).toBe("POST");
            expect(options?.body).not.toContain("Avery");
            const { type, encryptedData, header } = JSON.parse(
                options?.body as string,
            ) as { type: string; encryptedData: string; header: string };
            expect(type).toBe("immich");
            const bytes = await decryptBlobBytes(
                { encryptedData, decryptionHeader: header },
                entityKey,
            );
            expect(JSON.parse(await gunzip(bytes))).toEqual({
                v: 1,
                kind: "edit",
                sourceId,
                name: "Avery",
            });
            Object.assign(edit, { encryptedData, header });
            return Response.json({ id: edit.id });
        })
        .mockImplementationOnce(() =>
            Promise.resolve(Response.json({ diff: [update, edit] })),
        )
        .mockResolvedValueOnce(Response.json({ diff: [] }));
    await store.edit({ sourceId, name: "Avery" });
    expect(store.snapshot?.people[0]).toMatchObject({
        name: "Avery",
        fileIDs: [1, 2],
    });
    expect(fetchMock).toHaveBeenCalledTimes(6);

    const other = new ImmichPeople(vi.fn());
    other.setLibrary({ ...library, hiddenFileIDs: new Set([1]) });
    await other.loadSaved();
    expect(fetchMock).toHaveBeenCalledTimes(6);
    expect(other.snapshot?.people[0]).toMatchObject({
        name: "Avery",
        fileIDs: [2],
    });
    fetchMock.mockRejectedValueOnce(new Error("offline"));
    await expect(other.pull()).rejects.toThrow("offline");
    expect(other.snapshot?.people[0]?.name).toBe("Avery");

    fetchMock
        .mockResolvedValueOnce(
            Response.json({
                diff: [
                    {
                        id: initial.id,
                        updatedAt: 14,
                        isDeleted: true,
                        encryptedData: null,
                        header: null,
                    },
                ],
            }),
        )
        .mockResolvedValueOnce(Response.json({ diff: [] }));
    await store.pull();
    expect(store.snapshot?.people).toEqual([]);
    expect(store.snapshot?.immich?.corrections).toEqual([]);
    fetchMock.mockResolvedValueOnce(Response.json({ diff: [] }));
    await other.pull();
    expect(other.snapshot?.people).toEqual([]);
    store.stop();
    expect(store.snapshot).toBeUndefined();
});

test("logout cancels a late diff before it can repopulate the cache", async () => {
    const store = new ImmichPeople(vi.fn());
    store.setLibrary(library);
    const key = await encryptBox(entityKey, masterKey);
    const entry = await workerRecord([1], 1);
    fetchMock
        .mockResolvedValueOnce(
            Response.json({
                encryptedKey: key.encryptedData,
                header: key.nonce,
            }),
        )
        .mockImplementationOnce(() => {
            store.stop();
            kv.clear();
            return Promise.resolve(Response.json({ diff: [entry] }));
        });
    await expect(store.pull()).rejects.toMatchObject({ name: "AbortError" });
    expect(kv.size).toBe(0);
    expect(store.snapshot).toBeUndefined();
});
