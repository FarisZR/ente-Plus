import type { PersonSuggestionUpdates } from "../ml/people";
import {
    clusterIDOf,
    fileIDOf,
    looseFaceOf,
    sourceOf,
    type ImmichEdit,
    type ImmichPeople,
    type WorkerPersonData,
} from "./people";

// Every screen changes people the way it changes Ente's own. These turn what
// changed into separate edits, so that two devices can change different details
// of the same person. See `worker_faces_db.dart` and
// `worker_person_service.dart` in the Android app.

const unnamed: WorkerPersonData = {
    name: "",
    assigned: [],
    rejectedFaceIDs: [],
    manuallyAssigned: [],
    isHidden: false,
};

/** Names or ignores a group or a single face. Returns the person's ID too. */
export const newPersonEdits = (
    people: ImmichPeople,
    data: Pick<WorkerPersonData, "name" | "isHidden">,
    clusterID: string,
    newID: () => string,
): [string, ImmichEdit[]] => {
    const source = sourceOf(clusterID);
    const root = source && people.roots.get(source);
    const person = root ?? newID();
    return [
        person,
        [
            ...(root
                ? []
                : [
                      { sourceId: person, created: true },
                      ...addFaceEdits(people, person, clusterID),
                  ]),
            ...detailEdits(person, unnamed, { ...unnamed, ...data }),
        ],
    ];
};

/** What to save after a screen changed this person. */
export const personEdits = (
    people: ImmichPeople,
    person: string,
    after: WorkerPersonData,
): ImmichEdit[] => {
    const before = people.persons.get(person)?.data;
    if (!before) throw new Error("This person is no longer available");
    const known = new Set(before.assigned.map(({ id }) => id));
    return [
        ...detailEdits(person, before, after),
        ...after.assigned.flatMap(({ id }) =>
            known.has(id) ? [] : assignEdits(people, person, id),
        ),
        ...after.manuallyAssigned.flatMap((fileID) =>
            before.manuallyAssigned.includes(fileID)
                ? []
                : addPhotoEdits(people, person, fileID),
        ),
    ];
};

const detailEdits = (
    sourceId: string,
    before: WorkerPersonData,
    after: WorkerPersonData,
): ImmichEdit[] => {
    const edits: ImmichEdit[] = [];
    const name = after.name?.trim() ?? "";
    if (name != before.name) edits.push({ sourceId, name });
    if (after.isHidden != before.isHidden)
        edits.push({ sourceId, hidden: after.isHidden });
    if (!!after.isPinned != !!before.isPinned)
        edits.push({ sourceId, pinned: !!after.isPinned });
    if (!!after.hideFromMemories != !!before.hideFromMemories)
        edits.push({ sourceId, hideFromMemories: !!after.hideFromMemories });
    if (after.birthDate != before.birthDate)
        edits.push({ sourceId, birthDate: after.birthDate ?? null });
    if (after.email != before.email || after.userID != before.userID)
        edits.push({
            sourceId,
            email: after.email ?? null,
            userID: after.userID ?? null,
        });
    if (after.avatarFaceID != before.avatarFaceID)
        edits.push({ sourceId, avatarFaceID: after.avatarFaceID ?? null });
    return edits;
};

const assignEdits = (
    people: ImmichPeople,
    person: string,
    clusterID: string,
): ImmichEdit[] => {
    if (
        people.clusterToPerson.get(clusterID) == person ||
        !people.clusters.has(clusterID)
    )
        return [];
    const sourceId = sourceOf(clusterID);
    if (!sourceId) return addFaceEdits(people, person, clusterID);
    return mergeEdits(people, person, sourceId);
};

const mergeEdits = (
    people: ImmichPeople,
    person: string,
    sourceId: string,
): ImmichEdit[] => [
    { sourceId, mergeInto: person },
    ...(people.persons.get(sourceId)?.data.isHidden
        ? [{ sourceId, hidden: false }]
        : []),
    ...unrejectEdits(people, person, sourceId),
];

/** Gives a single face to a person, or back to the one it was removed from. */
const addFaceEdits = (
    people: ImmichPeople,
    person: string,
    clusterID: string,
): ImmichEdit[] => {
    const face = looseFaceOf(clusterID);
    if (!face) return [];
    const { id, fileID, edges } = face;
    const previous = people.clusterToPerson.get(clusterID);
    const edits = previous ? dropPhotoEdits(people, previous, fileID) : [];
    const owner = people.owners.get(id);
    if (owner && people.roots.get(owner) == person)
        return [...edits, ...restorePhotoEdits(people, person, fileID)];
    return [
        ...edits,
        { sourceId: person, fileID, included: true, face: edges },
    ];
};

/** Someone removed this photo earlier and wants it back. */
const restorePhotoEdits = (
    people: ImmichPeople,
    person: string,
    fileID: number,
): ImmichEdit[] =>
    people
        .sourcesOf(person)
        .filter((id) => people.edits.get(id)?.excluded.has(fileID))
        .map((sourceId) => ({ sourceId, fileID, excluded: false }));

const addPhotoEdits = (
    people: ImmichPeople,
    person: string,
    fileID: number,
): ImmichEdit[] => {
    const restored = restorePhotoEdits(people, person, fileID);
    return restored.length
        ? restored
        : [{ sourceId: person, fileID, included: true, face: null }];
};

const dropPhotoEdits = (
    people: ImmichPeople,
    person: string,
    fileID: number,
): ImmichEdit[] =>
    people
        .sourcesOf(person)
        .filter((id) => people.edits.get(id)?.included.has(fileID))
        .map((sourceId) => ({ sourceId, fileID, included: false, face: null }));

const unrejectEdits = (
    people: ImmichPeople,
    person: string,
    other: string,
): ImmichEdit[] => {
    const root = (id: string) => people.roots.get(id) ?? id;
    return [
        [person, other],
        [other, person],
    ].flatMap(([a, b]) =>
        people
            .sourcesOf(root(a!))
            .flatMap((sourceId) =>
                [...(people.edits.get(sourceId)?.rejected ?? [])]
                    .filter((id) => people.roots.get(id) == root(b!))
                    .map((notPerson) => ({
                        sourceId,
                        notPerson,
                        rejected: false,
                    })),
            ),
    );
};

/** Undoes a merge. The rest keeps the name if the first profile leaves. */
const separateEdits = (
    people: ImmichPeople,
    person: string,
    clusterID: string,
): ImmichEdit[] => {
    const sourceId = sourceOf(clusterID);
    if (!sourceId)
        return dropPhotoEdits(people, person, looseFaceOf(clusterID)!.fileID);
    const edits: ImmichEdit[] = [{ sourceId, mergeInto: null }];
    if (sourceId != person) return edits;
    const { data } = people.persons.get(person)!;
    const [first, ...rest] = data.assigned.flatMap(({ id }) =>
        id == clusterID ? [] : (sourceOf(id) ?? []),
    );
    if (!first) return edits;
    return [
        ...edits,
        { sourceId, name: "" },
        { sourceId: first, mergeInto: null },
        ...detailEdits(first, unnamed, { ...data, avatarFaceID: undefined }),
        ...rest.map((id) => ({ sourceId: id, mergeInto: first })),
    ];
};

/** Saves the answers to "Review suggestions" and the changes of earlier ones. */
export const suggestionEdits = (
    people: ImmichPeople,
    person: string,
    updates: PersonSuggestionUpdates,
): ImmichEdit[] =>
    [...updates].flatMap(([clusterID, update]) => {
        const source = sourceOf(clusterID);
        if (update == "assign") return assignEdits(people, person, clusterID);
        const separate =
            people.clusterToPerson.get(clusterID) == person
                ? separateEdits(people, person, clusterID)
                : [];
        if (!source) return separate;
        if (update == "reset")
            return [...separate, ...unrejectEdits(people, person, source)];
        return [
            ...separate,
            { sourceId: person, notPerson: source, rejected: true },
        ];
    });

/**
 * Forgets what people said about someone. Their photos stay grouped the way the
 * worker found them.
 */
export const removePersonEdits = (
    people: ImmichPeople,
    person: string,
): ImmichEdit[] => [
    ...detailEdits(person, people.persons.get(person)!.data, unnamed),
    ...people
        .sourcesOf(person)
        .flatMap((sourceId): ImmichEdit[] => [
            ...(sourceId == person ? [] : [{ sourceId, mergeInto: null }]),
            ...[...(people.edits.get(sourceId)?.included.keys() ?? [])].map(
                (fileID) => ({ sourceId, fileID, included: false, face: null }),
            ),
        ]),
];

/** The ID of the profile behind a person or a group of a person. */
const rootOf = (people: ImmichPeople, personID: string) => {
    if (people.persons.has(personID)) return personID;
    const source = sourceOf(personID);
    return source && people.roots.get(source);
};

/** Makes one person out of several. Returns the ID of the kept one too. */
export const mergePeopleEdits = (
    people: ImmichPeople,
    targetID: string,
    otherIDs: string[],
    newID: () => string,
): [string, ImmichEdit[]] => {
    const root = rootOf(people, targetID);
    const [target, edits] = root
        ? [root, []]
        : newPersonEdits(people, { isHidden: false }, targetID, newID);
    return [
        people.persons.has(target) ? target : clusterIDOf(target),
        [
            ...edits,
            ...otherIDs.flatMap((id) => {
                const other = rootOf(people, id);
                if (!other) return addFaceEdits(people, target, id);
                return other == target ? [] : mergeEdits(people, target, other);
            }),
        ],
    ];
};

/** For photos which do not show this person. */
export const removePhotosEdits = (
    people: ImmichPeople,
    personID: string,
    fileIDs: number[],
): ImmichEdit[] => {
    const root = rootOf(people, personID);
    if (!root) return [];
    const selected = new Set(fileIDs);
    const edits = [...selected].flatMap((id) =>
        dropPhotoEdits(people, root, id),
    );
    const removed = new Set<string>();
    for (const [faceID, owner] of people.owners) {
        const fileID = fileIDOf(faceID);
        if (!selected.has(fileID) || people.roots.get(owner) != root) continue;
        const key = `${owner}/${fileID}`;
        if (removed.has(key)) continue;
        removed.add(key);
        edits.push({ sourceId: owner, fileID, excluded: true });
    }
    return edits;
};
