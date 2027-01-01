import { decryptBlobBytes, encryptBlob } from "ente-base/crypto";
import { authenticatedRequestHeaders, ensureOk } from "ente-base/http";
import { getKV, removeKV, setKV } from "ente-base/kv";
import { apiURL, customAPIOrigin } from "ente-base/origins";
import { z } from "zod";
import { ensureMasterKeyFromSession } from "../account-keys";
import { decryptEntityKey } from "../user-entity";
import type { LocalUserEntity } from "../user-entity/db";
import {
    getUserEntityKey,
    postUserEntity,
    RemoteUserEntityKey,
} from "../user-entity/remote";
import {
    ImmichEditRecord,
    peopleNamespace,
    PeopleRecord,
    type ImmichEdit,
} from "./people";
import { decodeScenes, type Scenes } from "./scenes";

// Keep stock, historical person and pre-migration Plus caches independent.
const firstCacheKey = `entity/person/${peopleNamespace}`;
const keyKey = `${firstCacheKey}/key`;
// Earlier versions skipped the records they did not know, so read all again.
const cacheKey = `${firstCacheKey}/2`;
const cursorKey = `${cacheKey}/cursor`;
const scenesKey = `${cacheKey}/scenes`;
const LocalPerson = z.object({
    id: z.string(),
    data: z.unknown(),
    updatedAt: z.number(),
});
const Cursor = z.object({
    time: z.int().nonnegative(),
    boundary: z.string().array(),
});

export const isSelfHosted = async () => {
    const origin = await customAPIOrigin();
    if (!origin || !URL.canParse(origin)) return false;
    const url = new URL(origin);
    return (
        (url.protocol === "https:" || url.protocol === "http:") &&
        !/^api\.ente\.(com|io)\.?$/i.test(url.hostname)
    );
};

// Existing deprecated person keys are also valid. A missing key is a normal
// stock account, and only the trusted worker may initialize it.
export const peopleKey = async (signal: AbortSignal) => {
    const cached = await getKV(keyKey);
    const remote = cached
        ? RemoteUserEntityKey.parse(cached)
        : await getUserEntityKey("person");
    if (!remote) return undefined;
    const key = await decryptEntityKey(
        remote,
        await ensureMasterKeyFromSession(),
    );
    signal.throwIfAborted();
    if (!cached) await setKV(keyKey, remote);
    return key;
};

export const postPeopleEdit = async (
    change: ImmichEdit,
    key: string,
    signal: AbortSignal,
) => {
    const record = ImmichEditRecord.parse({
        ...change,
        namespace: peopleNamespace,
        v: 1,
        kind: "edit",
    });
    const blob = await encryptBlob(
        new TextEncoder().encode(JSON.stringify(record)),
        key,
    );
    signal.throwIfAborted();
    await postUserEntity("person", blob);
};

export const savedPeople = async () =>
    LocalPerson.array().parse((await getKV(cacheKey)) ?? []);

export const savedCursor = async () =>
    Cursor.optional().parse(await getKV(cursorKey));

export const savedScenes = async () =>
    ((await getKV(scenesKey)) as Scenes | undefined) ?? new Map();

const Change = z.object({
    id: z.string(),
    encryptedData: z.string().nullable(),
    header: z.string().nullable(),
    isDeleted: z.boolean(),
    updatedAt: z.number(),
});
type Change = z.infer<typeof Change>;

/** Like `userEntityDiff`, for a caller which decrypts only what is new. */
const fetchPage = async (sinceTime: number, limit: number) => {
    const res = await fetch(
        await apiURL("/user-entity/entity/diff", {
            type: "person",
            sinceTime,
            limit,
        }),
        { headers: await authenticatedRequestHeaders() },
    );
    ensureOk(res);
    return z.object({ diff: Change.array() }).parse(await res.json()).diff;
};

const decode = async (change: Change, key: string) => {
    const { encryptedData, header, isDeleted } = change;
    if (isDeleted) return {};
    if (!encryptedData || !header)
        throw new Error("Missing encrypted person data");
    const bytes = await decryptBlobBytes(
        { encryptedData, decryptionHeader: header },
        key,
    );
    // Historical rows can contain different payloads. Never cache or display
    // them as enhanced profiles, even if a legacy field happens to match.
    let json: unknown;
    try {
        json = JSON.parse(
            new TextDecoder("utf-8", { fatal: true }).decode(bytes),
        );
    } catch {
        return {};
    }
    const data = PeopleRecord.safeParse(json).data;
    return data ? { data } : { scene: decodeScenes(json) };
};

const marker = (row: Change) => `${row.id}:${row.isDeleted ? "-" : row.header}`;
// A record about what photos show takes 70 KB.
const pageSize = 100;

const maxTime = (page: Change[]) =>
    page.reduce((max, row) => Math.max(max, row.updatedAt), 0);

export const pullPeople = async (key: string, signal: AbortSignal) => {
    const cursor = await savedCursor();
    let time = cursor?.time ?? 0;
    const boundary = new Set(cursor?.boundary);
    // Museum's sinceTime is exclusive. Replay the last microsecond to catch
    // late arrivals without repeatedly decrypting unchanged rows.
    let after = Math.max(0, time - 1);
    let limit = pageSize;
    let items: Map<string, LocalUserEntity> | undefined;
    let scenes: Scenes | undefined;
    while (true) {
        signal.throwIfAborted();
        const page = await fetchPage(after, limit);
        if (!page.length) break;
        if (page.some((row) => row.updatedAt <= after))
            throw new Error("People sync cursor did not advance");
        // Older Museum versions can split a timestamp with LIMIT. Only
        // commit complete timestamps. If the entire page is tied, grow the
        // request up to Museum's maximum instead of skipping unseen rows.
        const end = maxTime(page);
        const complete =
            page.length === limit
                ? page.filter((r) => r.updatedAt < end)
                : page;
        if (!complete.length) {
            if (limit === 5000)
                throw new Error(
                    "Too many People changes at the same timestamp",
                );
            limit = Math.min(5000, limit * 2);
            continue;
        }
        const changes = complete.filter(
            (row) => row.updatedAt !== time || !boundary.has(marker(row)),
        );
        if (changes.length) {
            items ??= new Map((await savedPeople()).map((e) => [e.id, e]));
            const decoded = await Promise.all(
                changes.map((row) => decode(row, key)),
            );
            const nextTime = maxTime(complete);
            if (nextTime !== time) boundary.clear();
            time = nextTime;
            for (const [i, row] of changes.entries()) {
                const { id, updatedAt } = row;
                const { data, scene } = decoded[i]!;
                if (scene) {
                    scenes ??= await savedScenes();
                    scenes.set(id, scene);
                } else if (data) items.set(id, { id, data, updatedAt });
                else if (!items.delete(id)) {
                    scenes ??= await savedScenes();
                    scenes.delete(id);
                }
                if (updatedAt === time) boundary.add(marker(row));
            }
        }
        if (page.length < limit) break;
        after = maxTime(complete);
        limit = pageSize;
    }

    if (!items) return { cursor };
    const entities = [...items.values()];
    const next = { time, boundary: [...boundary].sort() };
    signal.throwIfAborted();
    if (scenes) await setKV(scenesKey, scenes);
    signal.throwIfAborted();
    await setKV(cacheKey, entities);
    signal.throwIfAborted();
    if (!cursor) {
        await removeKV(firstCacheKey);
        await removeKV(`${firstCacheKey}/cursor`);
    }
    await setKV(cursorKey, next);
    return { cursor: next, entities, scenes };
};
