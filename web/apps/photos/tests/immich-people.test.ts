import type { EnteFile } from "ente-media/file";
import {
    projectImmichPeople,
    readImmichIndex,
    type ImmichLibrary,
} from "ente-new/photos/services/immich/people";
import type { LocalUserEntity } from "ente-new/photos/services/user-entity/db";
import { describe, expect, test } from "vitest";
import { getAvailableFileActions } from "../src/utils/file-actions";
import { sortPeople } from "../src/utils/people-sort";

const file = (id: number) => ({ id }) as EnteFile;
const library = (overrides?: Partial<ImmichLibrary>): ImmichLibrary => ({
    collectionFiles: [1, 2, 3, 4, 5, 6, 7].map(file),
    hiddenFileIDs: new Set(),
    tempHiddenFileIDs: new Set(),
    tempDeletedFileIDs: new Set(),
    trashItems: [],
    ...overrides,
});

const a = "00000000-0000-4000-8000-000000000001";
const b = "00000000-0000-4000-8000-000000000002";
const c = "00000000-0000-4000-8000-000000000003";
const d = "00000000-0000-4000-8000-000000000004";

const person = (
    sourceId: string,
    fileIDs: number[],
    extra = {},
): LocalUserEntity => ({
    id: `worker-${sourceId}`,
    updatedAt: 1,
    data: {
        namespace: "ente-plus.people",
        v: 1,
        kind: "person",
        sourceId,
        name: "",
        fileIDs,
        avatar: "YWJj",
        avatarMime: "image/jpeg",
        ...extra,
    },
});
const edit = (
    sourceId: string,
    fields: object,
    updatedAt = 2,
    id = JSON.stringify(fields),
): LocalUserEntity => ({
    id,
    updatedAt,
    data: {
        namespace: "ente-plus.people",
        v: 1,
        kind: "edit",
        sourceId,
        ...fields,
    },
});

const project = (...rows: LocalUserEntity[]) =>
    projectImmichPeople(readImmichIndex(rows), library());

describe("Synced People", () => {
    test("faces and details from newer apps change nothing here", () => {
        const plain = project(person(a, [1, 2]), person(b, [3]));
        const newer = project(
            person(a, [1, 2], { faces: [[1, [0, 0, 50000, 50000], 90, 1]] }),
            person(b, [3]),
            edit(a, { birthDate: "1990-02-28" }),
            edit(a, { birthDate: null }, 3),
            edit(b, { isMe: true }),
            edit(b, { hideFromMemories: true }),
        );
        expect(newer).toEqual(plain);
    });

    test("requires an exact namespace on both profiles and edits", () => {
        for (const namespace of [
            undefined,
            null,
            "ente-plus.people ",
            "other",
            1,
        ]) {
            const state = project(
                person(a, [1], { name: "Alex" }),
                person(b, [2], { namespace }),
                edit(a, { name: "Old name", namespace }),
                edit(a, { hidden: true, namespace }),
                edit(a, { mergeInto: b, namespace }),
            );
            expect(state.people).toHaveLength(1);
            expect(state.people[0]).toMatchObject({ id: a, name: "Alex" });
            expect(state.immich?.corrections).toEqual([]);
        }
    });

    test("limits matches, counts and portraits to current, visible Ente files", () => {
        const index = readImmichIndex([
            person(a, [1, 2, 3, 4, 5, 6, 8, 1], { avatarFileID: 3 }),
            person(b, [2, 3, 4, 5, 8]),
            person(c, [7, 8]),
            person(d, [7, 8], { avatarFileID: 7, avatarMime: "image/webp" }),
        ]);
        const state = projectImmichPeople(
            index,
            library({
                hiddenFileIDs: new Set([2]),
                tempHiddenFileIDs: new Set([3]),
                tempDeletedFileIDs: new Set([4]),
                trashItems: [{ file: file(5) }],
            }),
        );
        expect(state.people.map(({ id }) => id)).toEqual([a, c, d]);
        expect(state.visiblePeople).toEqual(state.people);
        expect(state.people[0]?.fileIDs).toEqual([1, 6]);
        expect(state.people[0]?.displayFaceFile.id).toBe(1);
        expect(state.people.map((p) => p.avatarURL)).toEqual([
            undefined,
            undefined,
            "data:image/webp;base64,YWJj",
        ]);
        expect(state.people.flatMap((p) => p.fileIDs)).toEqual([1, 6, 7, 7]);
    });

    test("applies independent field and file overrides after refresh, with stable ties", () => {
        const state = project(
            edit(a, { name: "First" }, 5, "a"),
            edit(a, { fileID: 2, excluded: false }, 4),
            {
                ...person(a, [1, 2, 3], { name: "worker", avatarFileID: 1 }),
                updatedAt: 9,
            },
            edit(a, { name: "Last" }, 5, "z"),
            edit(a, { fileID: 2, excluded: true }),
            edit(a, { fileID: 1, excluded: true }),
            edit(a, { hidden: true }),
            edit(a, { hidden: false }, 3),
            edit(a, { name: "Invalid edit", hidden: true }, 7),
            edit(a, { name: "Old" }, 1),
            person(a, [4, 5]),
            person(b, [6], { v: 2 }),
        );
        expect(state.people).toHaveLength(1);
        expect(state.people[0]).toMatchObject({
            id: a,
            name: "Last",
            fileIDs: [2, 3],
            avatarURL: undefined,
        });
        expect(state.immich?.corrections.map(({ undo }) => undo)).toEqual([
            { sourceId: a, fileID: 1, excluded: false },
        ]);
    });

    test("deduplicates chains, applies child and root exclusions, and undoes a merge", () => {
        const rows = [
            person(a, [1, 2], { name: "Alex", avatarFileID: 1 }),
            person(b, [2, 3, 4], { name: "Ali" }),
            person(c, [4, 5, 6]),
            edit(b, { mergeInto: a }),
            edit(c, { mergeInto: b }),
            edit(a, { fileID: 5, excluded: true }),
            edit(b, { fileID: 3, excluded: true }),
            edit(c, { fileID: 4, excluded: true }),
        ];
        const merged = project(...rows);
        expect(merged.visiblePeople).toHaveLength(1);
        expect(merged.visiblePeople[0]).toMatchObject({
            id: a,
            name: "Alex",
            avatarURL: "data:image/jpeg;base64,YWJj",
            fileIDs: [1, 2, 4, 6],
        });
        expect(merged.immich?.corrections).toHaveLength(5);
        const undone = project(...rows, edit(b, { mergeInto: null }, 3));
        expect(undone.people.find((p) => p.id === b)?.fileIDs).toEqual([
            2, 4, 5, 6,
        ]);
        expect(undone.people.find((p) => p.id === a)?.fileIDs).toEqual([1, 2]);
    });

    test("hides whole roots or individual children and never surfaces hidden Ente files in undo", () => {
        const rows = [
            person(a, [1]),
            person(b, [2, 8]),
            person(c, [8]),
            edit(b, { mergeInto: a }),
            edit(c, { hidden: true }),
            edit(c, { fileID: 8, excluded: true }),
        ];
        const child = project(...rows, edit(b, { hidden: true }));
        expect(child.people[0]?.fileIDs).toEqual([1]);
        const root = project(...rows, edit(a, { hidden: true }));
        expect(root.visiblePeople).toEqual([]);
        expect(root.immich?.byID.size).toBe(0);
        expect(
            root.immich!.corrections.map((c) => c.file.id).toSorted(),
        ).toEqual([1, 2]);
    });

    test("can restore an ignored merge after the root's original photos disappear", () => {
        const rows = [
            person(a, [8], { name: "Alex", avatarFileID: 8 }),
            person(b, [2]),
            edit(b, { mergeInto: a }),
            edit(a, { hidden: true }),
        ];
        const hidden = project(...rows);
        expect(hidden.immich?.byID.size).toBe(0);
        expect(hidden.immich?.corrections).toContainEqual({
            name: "Alex",
            file: file(2),
            avatarURL: undefined,
            undo: { sourceId: a, hidden: false },
        });
        const restored = project(...rows, edit(a, { hidden: false }, 3));
        expect(restored.immich?.byID.get(a)).toMatchObject({
            name: "Alex",
            fileIDs: [2],
            avatarURL: undefined,
        });
    });

    test("chooses the smallest member of a cycle, excluding a smaller incoming source", () => {
        const rows = [
            person(a, [1]),
            person(b, [2]),
            person(c, [3]),
            person(d, [4]),
            edit(a, { mergeInto: c }),
            edit(b, { mergeInto: d }),
            edit(c, { mergeInto: b }),
            edit(d, { mergeInto: c }),
        ];
        for (const input of [rows, rows.toReversed()]) {
            const state = project(...input);
            expect(state.people.map(({ id }) => id)).toEqual([b]);
            expect(state.people[0]?.fileIDs.toSorted()).toEqual([1, 2, 3, 4]);
        }
    });

    test("ignores self or absent targets, unsafe MIME types and malformed records", () => {
        const state = project(
            person(a, [2], { name: "A", avatarMime: "image/svg+xml" }),
            person(b, [1, 2]),
            person(c, [-1]),
            edit(a, { mergeInto: a }),
            edit(b, { mergeInto: d }),
        );
        expect(state.people.map((p) => p.id)).toEqual([a, b]);
        expect(state.people[0]?.avatarURL).toBeUndefined();
        expect(state.immich!.corrections).toEqual([]);
    });

    test("keeps all unnamed groups and sorts named people first", () => {
        const state = project(
            person(a, [1, 2, 3], { name: "Former name" }),
            person(b, [1]),
            person(c, [3]),
            edit(a, { name: "" }),
            edit(c, { name: "  Carlos " }),
        );
        expect(
            sortPeople(state.visiblePeople, "count-desc").map((p) => p.name),
        ).toEqual(["Carlos", undefined, undefined]);
    });
});

describe("Automatic People merges", () => {
    const suggested = (id: string, target: string, files: number[]) =>
        person(id, files, { suggestedMergeInto: target });

    test("uses the kept portrait and offers a lasting undo for the suggested profile", () => {
        const rows = [
            person(a, [1], { name: "Alex", avatarFileID: 1 }),
            suggested(b, a, [2, 3, 4]),
            edit(b, { fileID: 3, excluded: true }),
            edit(a, { fileID: 4, excluded: true }),
        ];
        const merged = project(...rows);
        expect(merged.people).toHaveLength(1);
        expect(merged.people[0]).toMatchObject({
            id: a,
            name: "Alex",
            avatarURL: "data:image/jpeg;base64,YWJj",
            fileIDs: [1, 2],
        });
        const undo = merged.immich?.corrections.find(
            (item) => "mergeInto" in item.undo,
        );
        expect(undo).toMatchObject({
            file: file(2),
            undo: { sourceId: b, mergeInto: null },
        });
        const split = edit(b, undo!.undo, 3);
        const updated = { ...suggested(b, c, [2, 3]), updatedAt: 4 };
        expect(project(...rows, split).people).toHaveLength(2);
        expect(
            project(...rows, split, updated, person(c, [5])).people,
        ).toHaveLength(3);
        // A fresh worker snapshot can also withdraw a suggestion on its own.
        expect(
            project(...rows, { ...person(b, [2]), updatedAt: 4 }).people,
        ).toHaveLength(2);
    });

    test("only folds currently unnamed, unhidden sources, and respects a hidden target", () => {
        const rows = [person(a, [1]), suggested(b, a, [2])];
        expect(project(...rows, edit(b, { name: "Sam" })).people).toHaveLength(
            2,
        );
        const named = person(b, [2], { name: "Sam", suggestedMergeInto: a });
        expect(project(rows[0]!, named).people).toHaveLength(2);
        expect(
            project(rows[0]!, named, edit(b, { name: "  " })).people,
        ).toHaveLength(1);
        const hidden = edit(b, { hidden: true });
        expect(readImmichIndex([...rows, hidden]).roots.get(b)).toBe(b);
        expect(
            project(...rows, hidden, edit(b, { hidden: false }, 4)).people,
        ).toHaveLength(1);
        expect(project(...rows, edit(a, { hidden: true })).people).toEqual([]);
    });

    test("protects both ends of previous manual merges after a split or a change of target", () => {
        const profiles = [
            person(a, [1]),
            suggested(b, a, [2]),
            suggested(c, a, [3]),
        ];
        const merged = edit(c, { mergeInto: b });
        const split = edit(c, { mergeInto: null }, 3);
        expect(project(...profiles, merged, split).people).toHaveLength(3);
        const changed = edit(c, { mergeInto: d }, 3);
        expect(project(...profiles, merged, changed).people).toHaveLength(3);
        expect(
            project(...profiles, edit(d, { mergeInto: b })).people,
        ).toHaveLength(2);
        expect(
            project(...profiles, edit(b, { mergeInto: b })).people,
        ).toHaveLength(1);
    });

    test("follows a manual merge but checks shared photos across the whole manual group", () => {
        const rows = [
            person(a, [1, 8]),
            person(b, [2]),
            suggested(c, b, [3]),
            suggested(d, b, [4, 8]),
            edit(b, { mergeInto: a }),
            edit(a, { fileID: 8, excluded: true }),
        ];
        const state = project(...rows);
        expect(state.immich?.byID.get(a)?.fileIDs).toEqual([1, 2, 3]);
        expect(state.immich?.byID.get(d)?.fileIDs).toEqual([4]);
    });

    test("accepts disjoint siblings and breaks sibling conflicts by UUID, independent of sync order", () => {
        const rows = [
            person(a, [1]),
            { ...suggested(b, a, [2, 5]), updatedAt: 5 },
            suggested(c, a, [3, 5]),
            suggested(d, a, [4]),
        ];
        for (const input of [rows, rows.toReversed()]) {
            const state = project(...input);
            expect(state.immich?.byID.get(a)?.fileIDs.toSorted()).toEqual([
                1, 2, 4, 5,
            ]);
            expect(state.immich?.byID.get(c)?.fileIDs).toEqual([3, 5]);
        }
    });

    test("rejects automatic chains and cycles without blocking a target with an ineligible suggestion", () => {
        const chain = [suggested(a, b, [1]), suggested(b, c, [2])];
        const state = project(...chain, person(c, [3]));
        expect(state.immich?.byID.get(a)?.fileIDs).toEqual([1]);
        expect(state.immich?.byID.get(c)?.fileIDs).toEqual([2, 3]);
        expect(project(...chain, suggested(c, a, [3])).people).toHaveLength(3);
        expect(
            project(...chain, person(c, [2, 3])).immich?.byID.get(b)?.fileIDs,
        ).toEqual([1, 2]);
    });

    test("keeps the person when a suggestion is malformed, absent or self-referential", () => {
        for (const suggestedMergeInto of [
            null,
            4,
            "bad",
            { id: a },
            [a],
            d,
            b,
        ]) {
            const state = project(
                person(a, [1]),
                person(b, [2], { suggestedMergeInto }),
            );
            expect(state.people).toHaveLength(2);
            expect(state.immich?.corrections).toEqual([]);
        }
    });
});

test("removing a mistaken match is specific to the synced person's gallery", () => {
    const context = {
        hasOwnFiles: true,
        hasOnlyOwnFiles: true,
        isInSearchMode: false,
        showAddPerson: false,
        showEditLocation: false,
        collectionSummary: undefined,
        barMode: "people" as const,
    };
    expect(getAvailableFileActions(context)).not.toContain("removeFromPerson");
    expect(
        getAvailableFileActions({ ...context, showRemoveFromPerson: true }),
    ).toContain("removeFromPerson");
    expect(
        getAvailableFileActions({
            ...context,
            showRemoveFromPerson: true,
            isInSearchMode: true,
        }),
    ).not.toContain("removeFromPerson");
});
