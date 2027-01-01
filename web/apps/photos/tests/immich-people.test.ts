import type { EnteFile } from "ente-media/file";
import {
    mergePeopleEdits,
    newPersonEdits,
    personEdits,
    removePersonEdits,
    removePhotosEdits,
    suggestionEdits,
} from "ente-new/photos/services/immich/edits";
import {
    ImmichEditRecord,
    ImmichPeople,
    PeopleRecord,
    type ImmichEdit,
} from "ente-new/photos/services/immich/people";
import {
    suggestionsAndChoices,
    viewPeople,
    type ImmichLibrary,
} from "ente-new/photos/services/immich/view";
import type { CGroup } from "ente-new/photos/services/user-entity";
import { beforeEach, describe, expect, test } from "vitest";
import { getAvailableFileActions } from "../src/utils/file-actions";

// The same rules as in the Android app, see `immich_people_test.dart` and
// `worker_people_test.dart`.

const a = "00000000-0000-4000-8000-00000000000a";
const b = "00000000-0000-4000-8000-00000000000b";
const c = "00000000-0000-4000-8000-00000000000c";
const d = "00000000-0000-4000-8000-00000000000d";
const absent = "10000000-0000-4000-8000-000000000000";
const [groupA, groupB, groupC] = [a, b, c].map((id) => `cluster_${id}`) as [
    string,
    string,
    string,
];

const people = { v: 1, namespace: "ente-plus.people" };
const face = (fileID: number, left = 0, count = 1) => [
    fileID,
    [left, 0, left + 1000, 1000],
    80,
    count,
    0,
];
const faceID = (fileID: number, left = 0) =>
    `${fileID}_${left}_0_${left + 1000}_1000`;

const row = (data: Record<string, unknown>, updatedAt = 1) => ({
    id: `entity-${String(data.sourceId)}-${updatedAt}`,
    data,
    updatedAt,
});
type Row = ReturnType<typeof row>;

const person = (
    sourceId: string,
    fileIDs: number[],
    extra: Record<string, unknown> = {},
    updatedAt = 1,
) =>
    row(
        {
            ...people,
            kind: "person",
            sourceId,
            name: "",
            avatar: "AQID",
            avatarMime: "image/jpeg",
            fileIDs,
            faces: fileIDs.map((id) => face(id)),
            ...extra,
        },
        updatedAt,
    );

let time = 1;
beforeEach(() => {
    time = 1;
});
const edit = (change: ImmichEdit) =>
    row({ ...people, kind: "edit", ...change }, ++time);

const native = (
    id: string,
    name: string,
    files: number[],
    details = {},
): CGroup => ({
    id,
    updatedAt: 1,
    data: {
        name,
        assigned: [
            { id: "cluster_x", faces: files.map((file) => `${file}_1_1_2_2`) },
        ],
        rejectedFaceIDs: [],
        manuallyAssigned: [],
        isHidden: false,
        ...details,
    },
});

const resolve = (rows: Row[], natives: CGroup[] = []) =>
    ImmichPeople.resolve(rows, natives)!;

const fileIDs = (faceIDs: Iterable<string>) =>
    [...faceIDs].map((id) => parseInt(id)).sort((x, y) => x - y);
const groups = (index: ImmichPeople) =>
    Object.fromEntries(
        [...index.clusters].map(([id, faces]) => [id, fileIDs(faces)]),
    );
const assigned = (index: ImmichPeople, id: string) =>
    index.persons.get(id)?.data.assigned.map((cluster) => cluster.id);

const file = (id: number) =>
    ({ id, metadata: { creationTime: id * 3600e6 } }) as EnteFile;
const library = (overrides?: Partial<ImmichLibrary>): ImmichLibrary => ({
    collectionFiles: Array.from({ length: 30 }, (_, i) => file(i + 1)),
    hiddenFileIDs: new Set(),
    tempHiddenFileIDs: new Set(),
    tempDeletedFileIDs: new Set(),
    trashItems: [],
    ...overrides,
});

describe("Records of the worker", () => {
    test("every edit is one change that older versions can skip", () => {
        const changes: ImmichEdit[] = [
            { sourceId: a, name: "Sam" },
            { sourceId: a, hidden: true },
            { sourceId: a, pinned: true },
            { sourceId: a, mergeInto: null },
            { sourceId: a, fileID: 3, excluded: true },
            { sourceId: a, fileID: 3, included: true, face: [0, 0, 9, 9] },
            { sourceId: a, notPerson: b, rejected: true },
            { sourceId: a, birthDate: "1990-02-03" },
            { sourceId: a, email: "a@example.org", userID: 7 },
            { sourceId: a, avatarFaceID: faceID(3) },
            { sourceId: a, hideFromMemories: true },
            { sourceId: a, created: true },
            { sourceId: a, splitFrom: b, faces: [faceID(3)] },
        ];
        const isEdit = (data: unknown) =>
            ImmichEditRecord.safeParse(data).success;
        for (const change of changes) {
            const { data } = edit(change);
            expect(isEdit(data), JSON.stringify(change)).toBe(true);
            expect(isEdit({ ...data, future: 1 })).toBe(false);
        }
        for (const bad of [
            { birthDate: "1990-13-40" },
            { fileID: 0, excluded: true },
            { fileID: 3, included: true, face: [9, 9, 0, 0] },
            { mergeInto: "someone" },
            { splitFrom: b, faces: ["3"] },
        ])
            expect(
                isEdit({ ...people, kind: "edit", sourceId: a, ...bad }),
            ).toBe(false);
    });

    test("foreign, malformed and future rows are not people", () => {
        const { data } = person(a, [1]);
        expect(PeopleRecord.safeParse(data).success).toBe(true);
        for (const change of [
            { namespace: "ente" },
            { v: 2 },
            { kind: "other" },
            { sourceId: "x" },
            { fileIDs: "1" },
            { fileIDs: [0] },
        ])
            expect(
                ImmichPeople.resolve([row({ ...data, ...change })]),
            ).toBeUndefined();
        expect(
            ImmichPeople.resolve([edit({ sourceId: a, name: "A" })]),
        ).toBeUndefined();
    });
});

describe("The worker's people", () => {
    test("become a person with a name or once ignored", () => {
        const rows = [person(a, [1, 2]), person(b, [3])];
        let index = resolve(rows);
        expect(index.persons.size).toBe(0);
        expect(groups(index)).toEqual({ [groupA]: [1, 2], [groupB]: [3] });
        rows.push(
            edit({ sourceId: a, name: " Alex " }),
            edit({ sourceId: b, hidden: true }),
        );
        index = resolve(rows);
        expect(index.persons.get(a)!.data).toMatchObject({
            name: "Alex",
            isHidden: false,
        });
        expect(index.persons.get(b)!.data.isHidden).toBe(true);
        expect([...index.clusterToPerson]).toEqual([
            [groupA, a],
            [groupB, b],
        ]);
        rows.push(
            edit({ sourceId: a, name: "" }),
            edit({ sourceId: b, hidden: false }),
        );
        expect(resolve(rows).persons.size).toBe(0);
    });

    test("show a merge before and after naming, and can undo it", () => {
        const rows = [
            person(a, [1]),
            person(b, [2]),
            person(c, [3]),
            edit({ sourceId: b, mergeInto: a }),
            edit({ sourceId: c, mergeInto: b }),
        ];
        expect(groups(resolve(rows))).toEqual({ [groupA]: [1, 2, 3] });
        rows.push(edit({ sourceId: a, name: "Alex" }));
        expect(assigned(resolve(rows), a)).toEqual([groupA, groupB, groupC]);
        rows.push(edit({ sourceId: b, mergeInto: null }));
        const index = resolve(rows);
        expect(assigned(index, a)).toEqual([groupA]);
        expect(groups(index)).toEqual({ [groupA]: [1], [groupB]: [2, 3] });
    });

    test("resolve cycles and missing targets the same everywhere", () => {
        const rows = [
            ...[a, b, c, d].map((id, i) => person(id, [i + 1])),
            edit({ sourceId: a, mergeInto: b }),
            edit({ sourceId: b, mergeInto: c }),
            edit({ sourceId: c, mergeInto: b }),
            edit({ sourceId: d, mergeInto: absent }),
        ];
        const expected = { [groupB]: [1, 2, 3], [`cluster_${d}`]: [4] };
        expect(groups(resolve(rows))).toEqual(expected);
        expect(groups(resolve(rows.reverse()))).toEqual(expected);
    });

    test("follow the worker's links except against what someone decided", () => {
        const rows = [
            person(a, [1]),
            person(b, [2], { suggestedMergeInto: a }),
            person(c, [1, 3], {
                suggestedMergeInto: a,
                faces: [face(1, 5000), face(3)],
            }),
        ];
        // Two faces in one photo are two people.
        expect(groups(resolve(rows))).toEqual({
            [groupA]: [1, 2],
            [groupC]: [1, 3],
        });
        const separate = { sourceId: b, mergeInto: null };
        for (const change of [
            { sourceId: b, name: "Bo" },
            { sourceId: b, hidden: true },
            { sourceId: a, notPerson: b, rejected: true },
            separate,
        ])
            expect(resolve([...rows, edit(change)]).roots.get(b)).toBe(b);
        rows.push(
            edit(separate),
            person(b, [2, 5], { suggestedMergeInto: a }, 50),
        );
        expect(resolve(rows).roots.get(b)).toBe(b);
    });

    test("contain photos and faces which were added by hand", () => {
        const rows = [
            person(a, [1], { name: "Alex" }),
            row({
                namespace: "ente-plus.index",
                v: 1,
                kind: "faces",
                faces: [face(8, 500)],
                noFaces: [9],
            }),
            edit({ sourceId: a, fileID: 9, included: true, face: null }),
            // The detector has moved the box since.
            edit({
                sourceId: a,
                fileID: 8,
                included: true,
                face: [600, 0, 1600, 1000],
            }),
        ];
        const index = resolve(rows);
        expect(index.persons.get(a)!.data.manuallyAssigned).toEqual([9]);
        expect(assigned(index, a)).toEqual([
            groupA,
            `cluster_${faceID(8, 500)}`,
        ]);
        expect([8, 9, 10].map((id) => index.isAnalyzed(id))).toEqual([
            true,
            true,
            false,
        ]);
    });

    test("can be split and joined again", () => {
        const rows = [
            person(a, [1, 2, 3], { name: "Alex" }),
            edit({ sourceId: b, splitFrom: a, faces: [faceID(2), faceID(3)] }),
            edit({ sourceId: c, splitFrom: b, faces: [faceID(3)] }),
        ];
        const parts = { [groupA]: [1], [groupB]: [2], [groupC]: [3] };
        expect(groups(resolve(rows))).toEqual(parts);
        rows.push(person(a, [1, 2, 3, 4], { name: "Alex" }, 90));
        expect(groups(resolve(rows))).toEqual({ ...parts, [groupA]: [1, 4] });
        rows.push(
            edit({ sourceId: b, mergeInto: a }),
            edit({ sourceId: c, mergeInto: a }),
        );
        expect(assigned(resolve(rows), a)).toHaveLength(3);
    });

    test("keep the name and details from before the worker", () => {
        const rows = [
            person(a, [1, 2, 3, 4, 5, 6]),
            person(b, [1, 2, 3, 20, 21]),
        ];
        const before = [
            native("ente", "Alex", [1, 2, 3, 4, 5], {
                birthDate: "1980-05-06",
                isPinned: true,
            }),
        ];
        const index = resolve(rows, before);
        expect([...index.persons.keys()]).toEqual([a]);
        expect(index.persons.get(a)!.data).toMatchObject({
            name: "Alex",
            birthDate: "1980-05-06",
            isPinned: true,
        });
        rows.push(
            edit({ sourceId: a, birthDate: null }),
            edit({ sourceId: a, pinned: false }),
        );
        const { data } = resolve(rows, before).persons.get(a)!;
        expect(data.birthDate).toBeUndefined();
        expect(data.isPinned).toBe(false);
    });

    test("are compared with each other for suggestions", () => {
        const rows = [
            person(a, [1, 2], { name: "Alex" }),
            person(b, [3, 4, 5], {
                similar: [
                    [a, 400],
                    [absent, 100],
                ],
            }),
            // Together in a photo, or too few photos to tell.
            person(c, [1, 2, 6], { similar: [[a, 300]] }),
            person(d, [7], { similar: [[a, 200]] }),
        ];
        expect([...resolve(rows).suggestions]).toEqual([[a, [groupB]]]);
        rows.push(edit({ sourceId: a, notPerson: b, rejected: true }));
        const index = resolve(rows);
        expect(index.suggestions.size).toBe(0);
        expect(index.rejections.get(a)).toEqual(new Set([groupB]));
    });

    test("still group photos for an earlier worker without faces", () => {
        const index = resolve([
            person(a, [1, 2], { name: "Alex", faces: undefined }),
        ]);
        expect(index.hasFaces).toBe(false);
        expect([...index.facesByFile.keys()]).toEqual([1, 2]);
        const { people } = viewPeople(index, library()).state;
        expect(people[0]!.fileIDs).toEqual([2, 1]);
    });
});

describe("Ente's screens", () => {
    test("only show what is in the visible photos", () => {
        const index = resolve([
            person(a, [1, 2, 3, 4, 5, 6, 40], {
                name: "Alex",
                avatarFileID: 3,
            }),
            person(b, [2, 3, 4, 5, 40]),
            person(c, [7, 40], { avatarFileID: 7, avatarMime: "image/webp" }),
        ]);
        const { state, portraits } = viewPeople(
            index,
            library({
                hiddenFileIDs: new Set([2]),
                tempHiddenFileIDs: new Set([3]),
                tempDeletedFileIDs: new Set([4]),
                trashItems: [{ file: file(5) }],
            }),
        );
        expect(state.people).toMatchObject([
            { id: a, type: "cgroup", fileIDs: [6, 1] },
            { id: groupC, type: "cluster", fileIDs: [7] },
        ]);
        expect([...portraits]).toEqual([
            [faceID(7), "data:image/webp;base64,AQID"],
        ]);
        // Ente lists smaller groups under "More faces".
        expect(state.visiblePeople.map(({ id }) => id)).toEqual([a]);
        expect(state.personByFaceID.get(faceID(6))!.id).toBe(a);
    });

    test("keep larger groups and point out unrecognized faces", () => {
        const many = Array.from({ length: 10 }, (_, i) => i + 1);
        const { state } = viewPeople(
            resolve([
                person(a, many),
                person(b, [11], { faces: [face(11, 0, 3)] }),
            ]),
            library(),
        );
        expect(state.visiblePeople.map(({ id }) => id)).toEqual([groupA]);
        expect(state.filesWithUnassignedFaces).toEqual(new Set([11]));
    });
});

describe("Changes made in Ente's screens", () => {
    let rows: Row[];
    const index = () => resolve(rows);
    const save = (edits: ImmichEdit[]) => {
        for (const change of edits) {
            const added = edit(change);
            expect(ImmichEditRecord.safeParse(added.data).success).toBe(true);
            rows.push(added);
        }
    };
    const name = (clusterID: string, name: string, newID = d) => {
        const [id, edits] = newPersonEdits(
            index(),
            { name, isHidden: false },
            clusterID,
            () => newID,
        );
        save(edits);
        return id;
    };
    const data = (id: string) => index().persons.get(id)!.data;

    test("name, edit and forget someone", () => {
        rows = [person(a, [1, 2, 3])];
        expect(name(groupA, "Alex")).toBe(a);
        const before = data(a);
        save(
            personEdits(index(), a, {
                ...before,
                name: "Alexa",
                birthDate: "1991-02-03",
                isPinned: true,
                hideFromMemories: true,
            }),
        );
        expect(data(a)).toMatchObject({
            name: "Alexa",
            birthDate: "1991-02-03",
            isPinned: true,
            hideFromMemories: true,
        });
        expect(personEdits(index(), a, data(a))).toEqual([]);
        save(personEdits(index(), a, { ...data(a), birthDate: undefined }));
        expect(data(a).birthDate).toBeUndefined();
        save(removePersonEdits(index(), a));
        expect(index().persons.size).toBe(0);
        expect(groups(index())).toEqual({ [groupA]: [1, 2, 3] });
    });

    test("answer and undo suggestions", () => {
        rows = [
            person(a, [1, 2]),
            person(b, [3, 4, 5], { similar: [[a, 380]] }),
            person(c, [6, 7, 8], { similar: [[a, 390]] }),
        ];
        name(groupA, "Alex");
        const shown = () => {
            const people = index();
            const { choices, suggestions } = suggestionsAndChoices(
                people,
                viewPeople(people, library()),
                a,
            );
            return {
                suggestions: suggestions.map(({ id }) => id),
                choices: choices.map(({ id, assigned, fixed }) => [
                    id,
                    assigned,
                    !!fixed,
                ]),
            };
        };
        expect(shown()).toEqual({
            suggestions: [groupB, groupC],
            choices: [[groupA, true, true]],
        });
        save(
            suggestionEdits(
                index(),
                a,
                new Map([
                    [groupB, "assign"],
                    [groupC, "rejectSuggestion"],
                ]),
            ),
        );
        expect(shown()).toEqual({
            suggestions: [],
            choices: [
                [groupA, true, true],
                [groupB, true, false],
                [groupC, false, false],
            ],
        });
        save(
            suggestionEdits(
                index(),
                a,
                new Map([
                    [groupB, "reset"],
                    [groupC, "reset"],
                ]),
            ),
        );
        expect(shown().choices).toEqual([[groupA, true, true]]);
    });

    test("make one person out of several", () => {
        rows = [
            person(a, [1, 2]),
            person(b, [3]),
            person(c, [4], { name: "Sasha" }),
        ];
        const [id, edits] = mergePeopleEdits(
            index(),
            groupA,
            [groupB, c],
            () => d,
        );
        save(edits);
        expect(id).toBe(groupA);
        expect(groups(index())).toEqual({ [groupA]: [1, 2, 3, 4] });
        name(groupA, "Alex");
        expect(assigned(index(), a)).toEqual([groupA, groupB, groupC]);
        save(
            suggestionEdits(
                index(),
                a,
                new Map([[groupB, "rejectSavedChoice"]]),
            ),
        );
        expect(assigned(index(), a)).toEqual([groupA, groupC]);
    });

    test("remove wrong photos, which can be named or brought back", () => {
        rows = [person(a, [1, 2, 3])];
        name(groupA, "Alex");
        save(removePhotosEdits(index(), a, [2, 3]));
        expect(groups(index())[groupA]).toEqual([1]);
        const loose = `cluster_${faceID(3)}`;
        expect(name(loose, "Bo")).toBe(d);
        expect(assigned(index(), d)).toEqual([loose]);
        // The plus button next to a face assigns it.
        save(
            personEdits(index(), a, {
                ...data(a),
                assigned: [
                    ...data(a).assigned,
                    { id: loose, faces: [faceID(3)] },
                ],
            }),
        );
        expect(groups(index())[groupA]).toEqual([1, 3]);
        expect(assigned(index(), d) ?? []).toEqual([]);
    });

    test("assign photos by hand", () => {
        rows = [person(a, [1])];
        name(groupA, "Alex");
        save(personEdits(index(), a, { ...data(a), manuallyAssigned: [7, 8] }));
        expect(data(a).manuallyAssigned).toEqual([7, 8]);
        save(removePhotosEdits(index(), a, [7]));
        expect(data(a).manuallyAssigned).toEqual([8]);
    });
});

test("a mistaken match can only be removed while showing a person", () => {
    const context = {
        hasOwnFiles: true,
        hasOnlyOwnFiles: true,
        isInSearchMode: false,
        showAddPerson: false,
        showEditLocation: false,
        collectionSummary: undefined,
        barMode: "people" as const,
    };
    const offers = (change: object) =>
        getAvailableFileActions({ ...context, ...change }).includes(
            "removeFromPerson",
        );
    expect(offers({})).toBe(false);
    expect(offers({ showRemoveFromPerson: true })).toBe(true);
    expect(offers({ showRemoveFromPerson: true, isInSearchMode: true })).toBe(
        false,
    );
});
