import {
    decryptBlobBytes,
    encryptBlob,
    encryptBox,
    generateBlobOrStreamKey,
    generateKey,
} from "ente-base/crypto";
import type { EnteFile } from "ente-media/file";
import * as recognizer from "ente-new/photos/services/immich";
import { ImmichStore } from "ente-new/photos/services/immich/store";
import { gzip } from "ente-new/photos/utils/gzip";
import { afterEach, beforeEach, expect, test, vi } from "vitest";

// Use the actual Ente crypto and UTF-8 JSON formats, with only the network and
// IndexedDB replaced for the Node test environment.
vi.mock("ente-base/crypto", () => import("ente-base/crypto/libsodium"));
vi.mock("ente-base/http", async (importOriginal) => ({
    ...(await importOriginal<typeof import("ente-base/http")>()),
    authenticatedRequestHeaders: () => Promise.resolve({}),
}));
vi.mock("ente-base/origins", () => ({
    customAPIOrigin: () => Promise.resolve(endpoint),
    apiURL: (path: string, search: Record<string, string>) =>
        Promise.resolve(
            `https://example.invalid${path}?${new URLSearchParams(search)}`,
        ),
}));
vi.mock("ente-new/photos/services/account-keys", () => ({
    ensureMasterKeyFromSession: () => Promise.resolve(masterKey),
}));
// Ente's own people have their own tests.
vi.mock("ente-new/photos/services/user-entity", async (importOriginal) => ({
    ...(await importOriginal<
        typeof import("ente-new/photos/services/user-entity")
    >()),
    pullUserEntities: () => Promise.resolve(false),
    savedCGroups: () => Promise.resolve([]),
}));
const kv = new Map<string, unknown>();
vi.mock("ente-base/kv", () => ({
    getKV: (key: string) => Promise.resolve(kv.get(key)),
    getKVN: (key: string) => Promise.resolve(kv.get(key)),
    setKV: (key: string, value: unknown) => {
        kv.set(key, value);
        return Promise.resolve();
    },
    removeKV: (key: string) => {
        kv.delete(key);
        return Promise.resolve();
    },
}));

const newStore = (onChange = vi.fn()) => {
    const store = new ImmichStore();
    store.onChange = onChange;
    return store;
};
const shown = (store: ImmichStore) => store.view?.state;

const sourceId = "6995e7cc-fa0c-40ea-baf9-d8c24ea6ecd4";
const file = (id: number) =>
    ({ id, metadata: { creationTime: -id * 3600e6 } }) as EnteFile;
const library = {
    collectionFiles: [file(1), file(2)],
    hiddenFileIDs: new Set<number>(),
    tempHiddenFileIDs: new Set<number>(),
    tempDeletedFileIDs: new Set<number>(),
    trashItems: [],
};
let endpoint: string | undefined;
let masterKey: string;
let entityKey: string;
const fetchMock = vi.fn<typeof fetch>();
const profile = (fileIDs: number[]) => ({
    namespace: "ente-plus.people",
    v: 1,
    kind: "person",
    sourceId,
    name: "",
    fileIDs,
    avatar: "",
    avatarMime: "",
});

const encryptedRow = async (id: string, updatedAt: number, data: unknown) => {
    const bytes =
        data instanceof Uint8Array
            ? data
            : new TextEncoder().encode(JSON.stringify(data));
    const blob = await encryptBlob(bytes, entityKey);
    return {
        id,
        updatedAt,
        isDeleted: false,
        encryptedData: blob.encryptedData,
        header: blob.decryptionHeader,
    };
};

const workerRecord = (fileIDs: number[], updatedAt: number) =>
    encryptedRow("worker", updatedAt, profile(fileIDs));

const tombstone = (id: string, updatedAt: number) => ({
    id,
    updatedAt,
    isDeleted: true,
    encryptedData: null,
    header: null,
});
const serveKey = async () => {
    const key = await encryptBox(entityKey, masterKey);
    fetchMock.mockResolvedValueOnce(
        Response.json({ encryptedKey: key.encryptedData, header: key.nonce }),
    );
};

beforeEach(async () => {
    endpoint = "http://127.0.0.1:8080";
    masterKey = await generateKey();
    entityKey = await generateBlobOrStreamKey();
    kv.clear();
    fetchMock.mockReset();
    vi.stubGlobal("fetch", fetchMock);
});
afterEach(() => vi.unstubAllGlobals());

test("a missing worker key never creates keys or replaces stock People", async () => {
    const store = newStore();
    store.setLibrary(library);
    fetchMock.mockResolvedValue(new Response(null, { status: 404 }));
    await store.loadSaved();
    await store.pull();
    expect(shown(store)).toBeUndefined();
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock.mock.calls[0]?.[0]).toBe(
        "https://example.invalid/user-entity/key?type=person",
    );
    expect(fetchMock.mock.calls[0]?.[1]?.method).toBeUndefined();
    await expect(
        store.save(() => [{ sourceId, name: "test" }]),
    ).rejects.toThrow("People index unavailable");
    expect(fetchMock.mock.calls.every(([, options]) => !options?.method)).toBe(
        true,
    );
    expect(kv.size).toBe(0);
});

test("pulls, edits and reloads the encrypted index offline, including tombstones", async () => {
    const onChanged = vi.fn();
    const store = newStore(onChanged);
    await serveKey();
    const initial = await workerRecord([1], 11);
    fetchMock.mockResolvedValueOnce(Response.json({ diff: [initial] }));
    await store.pull();
    expect(shown(store)).toBeUndefined();
    store.setLibrary(library);
    expect(shown(store)?.people[0]).toMatchObject({
        fileIDs: [1],
        name: undefined,
    });
    expect(fetchMock.mock.calls[1]?.[0]).toContain("type=person&sinceTime=0");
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
            expect(options?.body).not.toContain("Zoë 田中");
            const { type, encryptedData, header } = JSON.parse(
                options?.body as string,
            ) as { type: string; encryptedData: string; header: string };
            expect(type).toBe("person");
            const bytes = await decryptBlobBytes(
                { encryptedData, decryptionHeader: header },
                entityKey,
            );
            expect(JSON.parse(new TextDecoder().decode(bytes))).toEqual({
                namespace: "ente-plus.people",
                v: 1,
                kind: "edit",
                sourceId,
                name: "Zoë 田中",
            });
            Object.assign(edit, { encryptedData, header });
            return Response.json({ id: edit.id });
        })
        .mockImplementationOnce(() =>
            Promise.resolve(Response.json({ diff: [update, edit] })),
        );
    await store.save(() => [{ sourceId, name: "Zoë 田中" }]);
    expect(fetchMock.mock.calls[3]?.[0]).toContain("type=person&sinceTime=10");
    expect(shown(store)?.people[0]).toMatchObject({
        name: "Zoë 田中",
        fileIDs: [1, 2],
    });
    expect(fetchMock).toHaveBeenCalledTimes(4);

    const other = newStore();
    other.setLibrary({ ...library, hiddenFileIDs: new Set([1]) });
    await other.loadSaved();
    expect(fetchMock).toHaveBeenCalledTimes(4);
    expect(shown(other)?.people[0]).toMatchObject({
        name: "Zoë 田中",
        fileIDs: [2],
    });
    fetchMock.mockRejectedValueOnce(new Error("offline"));
    await expect(other.pull()).rejects.toThrow("offline");
    expect(shown(other)?.people[0]?.name).toBe("Zoë 田中");

    fetchMock.mockResolvedValueOnce(
        Response.json({ diff: [tombstone(initial.id, 14)] }),
    );
    await store.pull();
    expect(shown(store)).toBeUndefined();
    fetchMock.mockResolvedValueOnce(Response.json({ diff: [] }));
    await other.pull();
    expect(shown(other)).toBeUndefined();
    void store.stop();
    expect(shown(store)).toBeUndefined();
});

test("logout cancels a late diff before it can repopulate the cache", async () => {
    const store = newStore();
    store.setLibrary(library);
    await serveKey();
    const entry = await workerRecord([1], 1);
    fetchMock.mockImplementationOnce(() => {
        void store.stop();
        kv.clear();
        return Promise.resolve(Response.json({ diff: [entry] }));
    });
    await expect(store.pull()).rejects.toMatchObject({ name: "AbortError" });
    expect(kv.size).toBe(0);
    expect(shown(store)).toBeUndefined();
});

test("hosted accounts do not read cached worker results or request a person key", async () => {
    await serveKey();
    fetchMock.mockResolvedValueOnce(
        Response.json({ diff: [await workerRecord([1], 10)] }),
    );
    await newStore().pull();
    fetchMock.mockClear();
    for (endpoint of [
        undefined,
        "https://api.ente.com",
        "https://API.ENTE.IO.:443",
        "bad origin",
    ]) {
        const store = newStore();
        store.setLibrary(library);
        await store.loadSaved();
        await store.pull();
        await expect(
            store.save(() => [{ sourceId, name: "No" }]),
        ).rejects.toThrow("unavailable");
        expect(shown(store)).toBeUndefined();
    }
    expect(fetchMock).not.toHaveBeenCalled();
});

test("legacy person rows and edit-only accounts do not replace native People or overwrite earlier caches", async () => {
    const old = [{ id: "old", data: profile([2]), updatedAt: 60 }];
    for (const type of ["person", "immich", "cgroup"]) {
        kv.set(`entity/${type}`, old);
        kv.set(`entity/${type}/time`, 60);
        kv.set(`entity/${type}/key`, "not a Plus key");
    }
    const before = new Map(kv);
    const store = newStore();
    store.setLibrary(library);
    await store.loadSaved();
    expect(shown(store)).toBeUndefined();

    const bare = { ...profile([1]), name: "Legacy", namespace: undefined };
    const legacy = await encryptedRow("old", 2, bare);
    const packed = await encryptedRow(
        "packed",
        3,
        await gzip(JSON.stringify(profile([2]))),
    );
    const unmarkedEdit = await encryptedRow("old-edit", 4, {
        v: 1,
        kind: "edit",
        sourceId,
        name: "Do not use",
    });
    const edit = await encryptedRow("edit", 5, {
        namespace: "ente-plus.people",
        v: 1,
        kind: "edit",
        sourceId,
        name: "Zoë",
    });
    await serveKey();
    fetchMock.mockResolvedValueOnce(
        Response.json({ diff: [legacy, packed, unmarkedEdit, edit] }),
    );
    await store.pull();
    expect(shown(store)).toBeUndefined();
    expect(fetchMock.mock.calls[1]?.[0]).toContain("type=person&sinceTime=0");
    await expect(store.save(() => [{ sourceId, name: "No" }])).rejects.toThrow(
        "unavailable",
    );
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(JSON.stringify([...kv].slice(before.size))).not.toContain("Legacy");

    fetchMock.mockResolvedValueOnce(
        Response.json({ diff: [edit, await workerRecord([1], 6)] }),
    );
    await store.pull();
    expect(shown(store)?.people[0]).toMatchObject({
        name: "Zoë",
        fileIDs: [1],
    });
    for (const [k, v] of before) expect(kv.get(k)).toEqual(v);
    expect(fetchMock.mock.calls.every(([, options]) => !options?.method)).toBe(
        true,
    );
});

test("replays older Museum page boundaries and picks up late changes at the cursor", async () => {
    const onChanged = vi.fn();
    const store = newStore(onChanged);
    store.setLibrary(library);
    await serveKey();
    const rows = [
        ...Array.from({ length: 499 }, (_, i) => tombstone(`older-${i}`, 4)),
        ...Array.from({ length: 500 }, (_, i) => tombstone(`tied-${i}`, 9)),
        await workerRecord([1, 2], 9),
    ];
    const calls: number[][] = [];
    fetchMock.mockImplementation((input) => {
        const params = new URL(input instanceof Request ? input.url : input)
            .searchParams;
        const sinceTime = Number(params.get("sinceTime"));
        const limit = Number(params.get("limit"));
        calls.push([sinceTime, limit]);
        return Promise.resolve(
            Response.json({
                diff: rows
                    .filter((r) => r.updatedAt > sinceTime)
                    .slice(0, limit),
            }),
        );
    });
    await store.pull();
    expect(calls).toEqual([
        [0, 100],
        [0, 200],
        [0, 400],
        [0, 800],
        [4, 100],
        [4, 200],
        [4, 400],
        [4, 800],
    ]);
    expect(shown(store)?.people[0]?.fileIDs).toEqual([1, 2]);
    await store.pull();
    expect(calls.at(-1)).toEqual([8, 800]);
    expect(onChanged).toHaveBeenCalledOnce();
    const edit = {
        namespace: "ente-plus.people",
        v: 1,
        kind: "edit",
        sourceId,
    };
    rows.push(
        await encryptedRow("z", 9, { ...edit, name: "Latest" }),
        await encryptedRow("a", 9, { ...edit, name: "Earlier" }),
    );
    const other = newStore();
    other.setLibrary(library);
    await other.pull();
    expect(shown(other)?.people[0]?.name).toBe("Latest");
    await store.pull();
    expect(shown(store)?.people[0]?.name).toBe("Latest");
    expect(onChanged).toHaveBeenCalledTimes(2);
});

test("does not skip a timestamp that saturates the Museum page size cap", async () => {
    const store = newStore();
    store.setLibrary(library);
    await serveKey();
    fetchMock.mockImplementation((input) => {
        const limit = Number(
            new URL(
                input instanceof Request ? input.url : input,
            ).searchParams.get("limit"),
        );
        return Promise.resolve(
            Response.json({
                diff: Array.from({ length: limit }, (_, i) =>
                    tombstone(String(i), 17),
                ),
            }),
        );
    });
    await expect(store.pull()).rejects.toThrow("same timestamp");
    expect(kv.has("entity/person/ente-plus.people/2/cursor")).toBe(false);
    expect(shown(store)).toBeUndefined();
});

test("a library without people can still be searched by what photos show", async () => {
    const vectors = new Int8Array(2 * 511);
    vectors[0] = vectors[511 + 1] = 127;
    const search = Float32Array.from({ length: 511 }, (_, i) => (i ? 0 : 1));
    const matches = () =>
        recognizer.sceneMatches("sunset", () => Promise.resolve(search));
    expect(await matches()).toBeUndefined();
    recognizer.store.scenes = new Map([["id", { fileIDs: [1, 2], vectors }]]);
    expect(recognizer.isActive()).toBe(false);
    expect(await matches()).toEqual(new Map([[1, 1]]));
});
