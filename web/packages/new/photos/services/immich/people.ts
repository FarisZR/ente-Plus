import type { EnteFile } from "ente-media/file";
import { z } from "zod";
import type { ImmichPerson, PeopleState } from "../ml/people";
import type { LocalUserEntity } from "../user-entity/db";

const fileID = z.int().positive();
export const peopleNamespace = "ente-plus.people";
const record = {
    namespace: z.literal(peopleNamespace),
    v: z.literal(1),
    sourceId: z.guid(),
};

const PersonRecord = z.object({
    ...record,
    kind: z.literal("person"),
    name: z.string(),
    fileIDs: fileID.array(),
    avatar: z.string(),
    avatarMime: z.string(),
    avatarFileID: fileID.nullish(),
    // A bad hint must not discard an otherwise valid worker profile.
    suggestedMergeInto: z.guid().optional().catch(undefined),
});
type PersonRecord = z.infer<typeof PersonRecord>;

const edit = { ...record, kind: z.literal("edit") };
export const ImmichEditRecord = z.union([
    z.strictObject({ ...edit, name: z.string() }),
    z.strictObject({ ...edit, hidden: z.boolean() }),
    z.strictObject({ ...edit, mergeInto: z.guid().nullable() }),
    z.strictObject({ ...edit, fileID, excluded: z.boolean() }),
]);
type Edit = z.infer<typeof ImmichEditRecord>;
type EditFields<T> = T extends Edit
    ? Omit<T, "namespace" | "kind" | "v">
    : never;
export type ImmichEdit = EditFields<Edit>;
export const PeopleRecord = z.union([PersonRecord, ImmichEditRecord]);

interface Overrides {
    name?: string;
    hidden?: boolean;
    mergeInto?: string | null;
    excluded: Set<number>;
}

const effectiveName = (source: PersonRecord, changes?: Overrides) =>
    (changes?.name ?? source.name).trim() || undefined;

export interface ImmichCorrection {
    name: string | undefined;
    file: EnteFile;
    avatarURL?: string;
    undo: ImmichEdit;
}

export interface ImmichLibrary {
    collectionFiles: EnteFile[];
    hiddenFileIDs: ReadonlySet<number>;
    tempHiddenFileIDs: ReadonlySet<number>;
    tempDeletedFileIDs: ReadonlySet<number>;
    trashItems: { file: EnteFile }[];
}

// Resolve chains once per sync, including cycles from concurrent offline views.
// The same root must win on Android, desktop and web, independent of input order.
const resolveRoots = (
    people: Map<string, PersonRecord>,
    edits: Map<string, Overrides>,
) => {
    const roots = new Map<string, string>();
    for (const id of people.keys()) {
        if (roots.has(id)) continue;
        const path = new Map<string, number>();
        let current = id;
        while (!roots.has(current) && !path.has(current)) {
            const next = edits.get(current)?.mergeInto;
            if (!next || next == current || !people.has(next)) break;
            path.set(current, path.size);
            current = next;
        }
        let root = roots.get(current) ?? current;
        const cycleStart = path.get(current);
        if (cycleStart !== undefined) {
            for (const [member, index] of path)
                if (index >= cycleStart && member < root) root = member;
        }
        roots.set(current, root);
        for (const member of path.keys()) roots.set(member, root);
    }
    return roots;
};

// Suggestions affect this snapshot only. Reuse the normal undo UI so that an
// explicit split is an encrypted manual edit and survives later worker updates.
const applyMergeSuggestions = (
    people: Map<string, PersonRecord>,
    edits: Map<string, Overrides>,
    roots: Map<string, string>,
    manualParticipants: Set<string>,
) => {
    const candidates = new Map<string, string>();
    const occupied = new Map<string, Set<number>>();
    for (const [id, source] of people) {
        const target =
            source.suggestedMergeInto && roots.get(source.suggestedMergeInto);
        const changes = edits.get(id);
        if (
            !target ||
            target === id ||
            manualParticipants.has(id) ||
            changes?.hidden ||
            effectiveName(source, changes)
        )
            continue;
        candidates.set(id, target);
        if (!occupied.has(target)) occupied.set(target, new Set());
    }
    if (!candidates.size) return;

    // Two people in one photo are evidence against a merge. Check the entire
    // manual group, even photos currently hidden or excluded on this device.
    for (const [id, person] of people) {
        const used = occupied.get(roots.get(id)!);
        if (used) for (const fileID of person.fileIDs) used.add(fileID);
    }
    const overlaps = (id: string, target: string) => {
        const used = occupied.get(target)!;
        return people.get(id)!.fileIDs.some((fileID) => used.has(fileID));
    };
    for (const [id, target] of candidates)
        if (overlaps(id, target)) candidates.delete(id);

    // Never chain suggestions. When two siblings conflict, the smaller UUID
    // wins on every client regardless of the order the server returned them.
    for (const id of [...candidates.keys()].sort()) {
        const target = candidates.get(id)!;
        if (candidates.has(target) || overlaps(id, target)) continue;
        const used = occupied.get(target)!;
        for (const fileID of people.get(id)!.fileIDs) used.add(fileID);
        roots.set(id, target);
        const changes = edits.get(id) ?? { excluded: new Set<number>() };
        edits.set(id, { ...changes, mergeInto: target });
    }
};

// Worker updates replace their own entities. Edits are append-only and win per
// field (or file) in server order, even after a later index refresh.
export const readImmichIndex = (entities: LocalUserEntity[]) => {
    const people = new Map<string, PersonRecord>();
    const edits = new Map<string, Overrides>();
    const manualParticipants = new Set<string>();
    for (const { data } of entities.toSorted(
        (a, b) =>
            a.updatedAt - b.updatedAt ||
            (a.id < b.id ? -1 : a.id > b.id ? 1 : 0),
    )) {
        const parsed = PeopleRecord.safeParse(data);
        if (!parsed.success) continue;
        const change = parsed.data;
        if (change.kind === "person") {
            people.set(change.sourceId, change);
            continue;
        }
        const current: Overrides = edits.get(change.sourceId) ?? {
            excluded: new Set(),
        };
        if ("name" in change) current.name = change.name;
        else if ("hidden" in change) current.hidden = change.hidden;
        else if ("mergeInto" in change) {
            if (change.mergeInto === change.sourceId) continue;
            // Protect both sides even after a later split or different merge.
            manualParticipants.add(change.sourceId);
            if (change.mergeInto) manualParticipants.add(change.mergeInto);
            current.mergeInto = change.mergeInto;
        } else if (change.excluded) current.excluded.add(change.fileID);
        else current.excluded.delete(change.fileID);
        edits.set(change.sourceId, current);
    }
    const roots = resolveRoots(people, edits);
    applyMergeSuggestions(people, edits, roots, manualParticipants);
    return { people, edits, roots };
};

export type ImmichIndex = ReturnType<typeof readImmichIndex>;

// An older worker may not identify the source photo. Only trust its crop when
// every candidate source photo is still visible and assigned to this person.
const avatarURL = (
    source: PersonRecord,
    eligible: (id: number) => boolean,
): string | undefined => {
    const { avatar, avatarMime, avatarFileID, fileIDs } = source;
    if (
        !avatar ||
        (avatarMime != "image/jpeg" && avatarMime != "image/webp") ||
        !fileIDs.length ||
        (avatarFileID != null
            ? !fileIDs.includes(avatarFileID) || !eligible(avatarFileID)
            : !fileIDs.every(eligible))
    )
        return undefined;
    return `data:${avatarMime};base64,${avatar}`;
};

export const projectImmichPeople = (
    { people: sources, edits, roots }: ImmichIndex,
    library: ImmichLibrary,
): PeopleState => {
    const files = new Map<number, EnteFile>();
    for (const file of library.collectionFiles) {
        if (
            !library.hiddenFileIDs.has(file.id) &&
            !library.tempHiddenFileIDs.has(file.id) &&
            !library.tempDeletedFileIDs.has(file.id)
        )
            files.set(file.id, file);
    }
    for (const { file } of library.trashItems) files.delete(file.id);

    const corrections: ImmichCorrection[] = [];
    const groups = new Map<string, Set<number>>();
    for (const [id, source] of sources) {
        const root = roots.get(id)!;
        const changes = edits.get(id);
        const rootChanges = edits.get(root);
        const eligible = (fileID: number) =>
            files.has(fileID) &&
            !changes?.excluded.has(fileID) &&
            !rootChanges?.excluded.has(fileID);

        const ids = groups.get(root) ?? new Set<number>();
        // Keep the hidden root's projected cover available for undo, including
        // when all its own photos were removed and only a child is visible.
        if (id === root || !changes?.hidden) {
            for (const fileID of source.fileIDs)
                if (eligible(fileID)) ids.add(fileID);
        }
        groups.set(root, ids);

        if (!changes) continue;
        const name = effectiveName(source, changes);
        const cover = source.fileIDs.find(eligible);
        if (cover !== undefined) {
            const tile = {
                name,
                file: files.get(cover)!,
                avatarURL: avatarURL(source, eligible),
            };
            if (id !== root && changes.hidden)
                corrections.push({
                    ...tile,
                    undo: { sourceId: id, hidden: false },
                });
            if (
                changes.mergeInto &&
                changes.mergeInto != id &&
                sources.has(changes.mergeInto)
            )
                corrections.push({
                    ...tile,
                    undo: { sourceId: id, mergeInto: null },
                });
        }
        for (const fileID of changes.excluded) {
            const file = files.get(fileID);
            if (file)
                corrections.push({
                    name,
                    file,
                    undo: { sourceId: id, fileID, excluded: false },
                });
        }
    }

    const people: ImmichPerson[] = [];
    for (const [id, ids] of groups) {
        if (!ids.size) continue;
        const root = sources.get(id)!;
        const fileIDs = [...ids];
        const person: ImmichPerson = {
            type: "immich",
            id,
            name: effectiveName(root, edits.get(id)),
            fileIDs,
            displayFaceFile: files.get(fileIDs[0]!)!,
            displayFaceID: undefined,
            avatarURL: avatarURL(root, (fileID) => ids.has(fileID)),
            isPinned: false,
            hideFromMemories: false,
        };
        if (edits.get(id)?.hidden) {
            corrections.push({
                name: person.name,
                file: person.displayFaceFile,
                avatarURL: person.avatarURL,
                undo: { sourceId: id, hidden: false },
            });
            continue;
        }
        people.push(person);
    }
    people.sort(
        (a, b) =>
            Number(!!b.name) - Number(!!a.name) ||
            b.fileIDs.length - a.fileIDs.length,
    );
    return {
        people,
        visiblePeople: people,
        personByFaceID: new Map(),
        filesWithUnassignedFaces: new Set(),
        immich: { byID: new Map(people.map((p) => [p.id, p])), corrections },
    };
};
