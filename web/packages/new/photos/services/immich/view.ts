import type { EnteFile } from "ente-media/file";
import { fileCreationPhotoSortTime } from "ente-media/file-metadata";
import type {
    CGroupPerson,
    ClusterPerson,
    PeopleState,
    Person,
    PersonSuggestionsAndChoices,
    PreviewableCluster,
} from "../ml/people";
import {
    byFaceQuality,
    clusterIDOf,
    fileIDOf,
    type ImmichPeople,
} from "./people";

export interface ImmichLibrary {
    collectionFiles: EnteFile[];
    hiddenFileIDs: ReadonlySet<number>;
    tempHiddenFileIDs: ReadonlySet<number>;
    tempDeletedFileIDs: ReadonlySet<number>;
    trashItems: { file: EnteFile }[];
}

/** The worker's people in the photos which are currently shown. */
export interface ImmichView {
    state: PeopleState;
    files: Map<number, EnteFile>;
    /** The portraits the worker made, by the face they show. */
    portraits: Map<string, string>;
}

const visibleFiles = (library: ImmichLibrary) => {
    const files = new Map<number, EnteFile>();
    for (const file of library.collectionFiles)
        if (
            !library.hiddenFileIDs.has(file.id) &&
            !library.tempHiddenFileIDs.has(file.id) &&
            !library.tempDeletedFileIDs.has(file.id)
        )
            files.set(file.id, file);
    for (const { file } of library.trashItems) files.delete(file.id);
    return files;
};

/** Ente only shows unnamed groups of this size right away. */
const minimumVisibleFaces = 10;

export const viewPeople = (
    people: ImmichPeople,
    library: ImmichLibrary,
): ImmichView => {
    const files = visibleFiles(library);
    const portraits = new Map<string, string>();
    const sortTimes = new Map(
        [...files].map(([id, file]) => [id, fileCreationPhotoSortTime(file)]),
    );

    // The same details as for Ente's own people, newest photo first.
    const appearance = (
        id: string,
        faceIDs: string[],
        manuallyAssigned: number[] = [],
        avatarFaceID?: string,
    ) => {
        const shown = faceIDs.filter((faceID) => files.has(fileIDOf(faceID)));
        const fileIDs = [
            ...new Set([
                ...shown.map(fileIDOf),
                ...manuallyAssigned.filter((fileID) => files.has(fileID)),
            ]),
        ].sort((a, b) => sortTimes.get(b)! - sortTimes.get(a)!);
        if (!fileIDs.length) return undefined;
        const bestIn = (fileID: number) => bestFaces(people, shown, fileID)[0];
        const portrait = people.portraits.get(id);
        const portraitFaceID =
            portrait && files.has(portrait.fileID)
                ? bestIn(portrait.fileID)
                : undefined;
        if (portrait && portraitFaceID)
            portraits.set(portraitFaceID, portrait.url);
        const displayFaceID =
            (avatarFaceID && files.has(fileIDOf(avatarFaceID))
                ? avatarFaceID
                : portraitFaceID) ??
            fileIDs.map(bestIn).find((faceID) => !!faceID) ??
            // Someone who was only added to photos by hand.
            `${fileIDs[0]}_${id}`;
        return {
            id,
            fileIDs,
            displayFaceID,
            displayFaceFile: files.get(fileIDOf(displayFaceID))!,
        };
    };

    const cgroupPeople = [...people.persons].flatMap(
        ([id, cgroup]): CGroupPerson[] => {
            const { data } = cgroup;
            const shown = appearance(
                id,
                data.assigned.flatMap(({ faces }) => faces),
                data.manuallyAssigned,
                data.avatarFaceID,
            );
            if (!shown) return [];
            return [
                {
                    ...shown,
                    type: "cgroup",
                    cgroup,
                    name: data.name,
                    isHidden: data.isHidden,
                    isPinned: data.isPinned ?? false,
                    hideFromMemories: data.hideFromMemories ?? false,
                },
            ];
        },
    );
    const clusterPeople = [...people.clusters].flatMap(
        ([id, faceIDs]): ClusterPerson[] => {
            if (people.clusterToPerson.has(id)) return [];
            const faces = [...faceIDs];
            const shown = appearance(id, faces);
            if (!shown) return [];
            return [
                {
                    ...shown,
                    type: "cluster",
                    cluster: { id, faces },
                    name: undefined,
                    isPinned: false,
                    hideFromMemories: false,
                },
            ];
        },
    );
    const sorted = <T extends Person>(ps: T[]) =>
        ps.sort(
            (a, b) =>
                Number(b.isPinned) - Number(a.isPinned) ||
                b.fileIDs.length - a.fileIDs.length,
        );
    const all: Person[] = [...sorted(cgroupPeople), ...sorted(clusterPeople)];

    const byID = new Map(all.map((person) => [person.id, person]));
    const personByFaceID = new Map<string, Person>();
    for (const [faceID, clusterID] of people.faceToCluster) {
        const person = byID.get(
            people.clusterToPerson.get(clusterID) ?? clusterID,
        );
        if (person) personByFaceID.set(faceID, person);
    }
    return {
        files,
        portraits,
        state: {
            people: all,
            visiblePeople: all.filter((p) =>
                p.type == "cgroup"
                    ? !p.isHidden
                    : p.cluster.faces.length >= minimumVisibleFaces,
            ),
            personByFaceID,
            // The worker counted more faces than it told us about.
            filesWithUnassignedFaces: new Set(
                [...people.facesByFile].flatMap(([fileID, faceIDs]) =>
                    files.has(fileID) &&
                    faceIDs.some(
                        (id) =>
                            (people.faces.get(id)?.facesInPhoto ?? 0) >
                            faceIDs.length,
                    )
                        ? [fileID]
                        : [],
                ),
            ),
            canMerge: true,
        },
    };
};

/** Faces without a known place in the photo come last. */
export const bestFaces = (
    people: ImmichPeople,
    faceIDs: Iterable<string>,
    fileID?: number,
) =>
    [...faceIDs]
        .filter((id) => fileID === undefined || fileIDOf(id) == fileID)
        .sort((a, b) => {
            const [x, y] = [people.faces.get(a), people.faces.get(b)];
            return x && y ? byFaceQuality(x, y) : Number(!!y) - Number(!!x);
        });

/** What "Review suggestions" shows for a person, see `SuggestionsDialog`. */
export const suggestionsAndChoices = (
    people: ImmichPeople,
    { files }: ImmichView,
    person: string,
): PersonSuggestionsAndChoices => {
    const previewable = (id: string): PreviewableCluster[] => {
        const faces = [...(people.clusters.get(id) ?? [])];
        const previewFaces = bestFaces(
            people,
            faces.filter((faceID) => files.has(fileIDOf(faceID))),
        )
            .slice(0, 4)
            .map((faceID) => ({ faceID, file: files.get(fileIDOf(faceID))! }));
        return previewFaces.length ? [{ id, faces, previewFaces }] : [];
    };
    const own = clusterIDOf(person);
    const assigned = (people.persons.get(person)?.data.assigned ?? [])
        .flatMap(({ id }) => previewable(id))
        // The profile which the others were merged into cannot leave.
        .sort(
            (a, b) =>
                Number(b.id == own) - Number(a.id == own) ||
                b.faces.length - a.faces.length,
        );
    const rejected = [...(people.rejections.get(person) ?? [])]
        .filter((id) => !people.clusterToPerson.has(id))
        .flatMap(previewable);
    return {
        choices: [
            ...assigned
                .slice(0, 1)
                .map((c) => ({ ...c, assigned: true, fixed: true })),
            ...[
                ...assigned.slice(1).map((c) => ({ ...c, assigned: true })),
                ...rejected.map((c) => ({ ...c, assigned: false })),
            ].sort((a, b) => b.faces.length - a.faces.length),
        ],
        suggestions: (people.suggestions.get(person) ?? [])
            .flatMap(previewable)
            .slice(0, 80),
    };
};
