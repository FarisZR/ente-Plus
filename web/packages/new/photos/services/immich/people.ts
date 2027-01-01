import { z } from "zod";
import type { CGroup } from "../user-entity";
import type { LocalUserEntity } from "../user-entity/db";

export const peopleNamespace = "ente-plus.people";

/**
 * Derived data which only the worker writes. Kept apart because earlier workers
 * refuse to touch an unknown kind of record in {@link peopleNamespace}.
 */
export const indexNamespace = "ente-plus.index";

/** Faces are located in units of 1/100000 of the image size. */
const faceScale = 100000;

type Edges = [left: number, top: number, right: number, bottom: number];

const Edge = z.int().min(0).max(faceScale);
const Edges = z
    .tuple([Edge, Edge, Edge, Edge])
    .refine(([left, top, right, bottom]) => left < right && top < bottom);

/** Where a person appears in a photo, as published by the worker. */
export interface ImmichFace {
    /** The same shape as the IDs of Ente's own faces. */
    id: string;
    fileID: number;
    edges: Edges;
    sharpness: number;
    /** Includes the faces which do not belong to any person. */
    facesInPhoto: number;
}

const newFace = (
    fileID: number,
    edges: Edges,
    sharpness = 0,
    facesInPhoto = 1,
): ImmichFace => ({
    id: `${fileID}_${edges.join("_")}`,
    fileID,
    edges,
    sharpness,
    facesInPhoto,
});

const PublishedFace = z.tuple([z.int(), Edges, z.int(), z.int(), z.int()]);

const parseFaces = (faces: unknown): ImmichFace[] =>
    Array.isArray(faces)
        ? faces.flatMap((face) => {
              const { data } = PublishedFace.safeParse(face);
              if (!data) return [];
              const [fileID, edges, sharpness, facesInPhoto] = data;
              return [newFace(fileID, edges, sharpness, facesInPhoto)];
          })
        : [];

/** Undefined for an ID which does not say where the face is. */
export const faceFromID = (id: string): ImmichFace | undefined => {
    const [fileID, ...edges] = id.split("_").map(Number);
    const { data } = Edges.safeParse(edges);
    return fileID && data ? newFace(fileID, data) : undefined;
};

export const faceBox = ({ edges }: ImmichFace) => {
    const [left, top, right, bottom] = edges;
    return {
        x: left / faceScale,
        y: top / faceScale,
        width: (right - left) / faceScale,
        height: (bottom - top) / faceScale,
    };
};

const area = ([left, top, right, bottom]: Edges) =>
    (right - left) * (bottom - top);

/** Detectors place the box of the same face a little differently. */
const isSameFace = (a: ImmichFace, b: ImmichFace) => {
    if (a.fileID != b.fileID) return false;
    const width =
        Math.min(a.edges[2], b.edges[2]) - Math.max(a.edges[0], b.edges[0]);
    const height =
        Math.min(a.edges[3], b.edges[3]) - Math.max(a.edges[1], b.edges[1]);
    if (width <= 0 || height <= 0) return false;
    const shared = width * height;
    return shared > (area(a.edges) + area(b.edges) - shared) / 2;
};

/** Sorts the best faces for a cover first: large and not blurry. */
export const byFaceQuality = (a: ImmichFace, b: ImmichFace) =>
    Number(b.sharpness >= 30) - Number(a.sharpness >= 30) ||
    area(b.edges) - area(a.edges) ||
    b.fileID - a.fileID;

const fileID = z.int().positive();
const person = {
    namespace: z.literal(peopleNamespace),
    v: z.literal(1),
    sourceId: z.guid(),
};

const PersonRecord = z.looseObject({
    ...person,
    kind: z.literal("person"),
    name: z.string(),
    fileIDs: fileID.array(),
    avatar: z.string(),
    avatarMime: z.string(),
    avatarFileID: fileID.nullish(),
});
type PersonRecord = z.infer<typeof PersonRecord>;

/** Faces which do not belong to any profile, so they can still be named. */
const FacesRecord = z.looseObject({
    namespace: z.literal(indexNamespace),
    v: z.literal(1),
    kind: z.literal("faces"),
    faces: z.unknown().array(),
});

const BirthDate = z
    .string()
    .refine(
        (date) =>
            /^\d{4}-\d{2}-\d{2}$/.test(date) &&
            !isNaN(Date.parse(date)) &&
            new Date(date).toISOString().startsWith(date),
    );

/**
 * A correction is its own encrypted entity with exactly one change. It never
 * overwrites the worker's record or an unrelated edit from another client.
 */
const change = <T extends z.core.$ZodLooseShape>(shape: T) =>
    z.strictObject({ ...person, kind: z.literal("edit"), ...shape });
export const ImmichEditRecord = z.union([
    change({ name: z.string() }),
    change({ hidden: z.boolean() }),
    change({ pinned: z.boolean() }),
    change({ hideFromMemories: z.boolean() }),
    change({ birthDate: BirthDate.nullable() }),
    change({ email: z.string().nullable(), userID: z.int().nullable() }),
    change({ avatarFaceID: z.string().nullable() }),
    change({ mergeInto: z.guid().nullable() }),
    /** Remembers that someone said these are two different people. */
    change({ notPerson: z.guid(), rejected: z.boolean() }),
    change({ fileID, excluded: z.boolean() }),
    /**
     * Adds a photo the worker did not find this person in. Without a face the
     * photo belongs to the person, but shows no face of them.
     */
    change({ fileID, included: z.boolean(), face: Edges.nullable() }),
    /** A person the worker has no profile of, such as someone in one photo. */
    change({ created: z.boolean() }),
    /** Gives faces a profile of their own if one contains several people. */
    change({
        splitFrom: z.guid(),
        faces: z
            .string()
            .refine((id) => !!faceFromID(id))
            .array(),
    }),
]);
type Edit = z.infer<typeof ImmichEditRecord>;
type Fields<T> = T extends Edit ? Omit<T, "namespace" | "kind" | "v"> : never;
export type ImmichEdit = Fields<Edit>;

/** What is kept on this device, other than the scenes. */
export const PeopleRecord = z.union([
    PersonRecord,
    FacesRecord,
    ImmichEditRecord,
]);

/**
 * What people decided about a profile. Most values stay undefined until then,
 * so that the details of the same person in Ente can apply.
 */
class Edits {
    updatedAt = 0;
    name?: string;
    hidden?: boolean;
    pinned?: boolean;
    mergeInto?: string | null;
    birthday?: { date: string | null };
    contact?: { email: string | null; userID: number | null };
    cover?: { faceID: string | null };
    hideFromMemories?: boolean;
    created = false;
    excluded = new Set<number>();
    included = new Map<number, Edges | null>();
    rejected = new Set<string>();

    apply(edit: Edit, updatedAt: number, manual: Set<string>) {
        this.updatedAt = updatedAt;
        const toggle = <T>(set: Set<T>, value: T, on: boolean) =>
            on ? set.add(value) : set.delete(value);
        if ("name" in edit) this.name = edit.name.trim();
        else if ("hidden" in edit) this.hidden = edit.hidden;
        else if ("pinned" in edit) this.pinned = edit.pinned;
        else if ("created" in edit) this.created = edit.created;
        else if ("birthDate" in edit) this.birthday = { date: edit.birthDate };
        else if ("email" in edit)
            this.contact = { email: edit.email, userID: edit.userID };
        else if ("avatarFaceID" in edit)
            this.cover = { faceID: edit.avatarFaceID };
        else if ("hideFromMemories" in edit)
            this.hideFromMemories = edit.hideFromMemories;
        else if ("mergeInto" in edit) {
            if (edit.mergeInto == edit.sourceId) return;
            // A previous separation is a durable veto, including after the
            // worker refreshes a record or the former target disappears.
            manual.add(edit.sourceId);
            if (edit.mergeInto) manual.add(edit.mergeInto);
            this.mergeInto = edit.mergeInto;
        } else if ("notPerson" in edit)
            toggle(this.rejected, edit.notPerson, edit.rejected);
        else if ("excluded" in edit)
            toggle(this.excluded, edit.fileID, edit.excluded);
        else if ("included" in edit) {
            if (edit.included) this.included.set(edit.fileID, edit.face);
            else this.included.delete(edit.fileID);
        }
    }
}

/** A profile of the worker, or one that someone made by hand. */
class Profile {
    name = "";
    updatedAt = 0;
    faces: ImmichFace[] = [];
    fileIDs = new Set<number>();
    record?: PersonRecord;

    constructor(readonly id: string) {}

    static published(record: PersonRecord, updatedAt: number) {
        const profile = new Profile(record.sourceId);
        profile.record = record;
        profile.name = record.name.trim();
        profile.updatedAt = updatedAt;
        profile.fileIDs = new Set(record.fileIDs);
        profile.faces = parseFaces(record.faces).filter((face) =>
            profile.fileIDs.has(face.fileID),
        );
        return profile;
    }

    /** Removes these faces. The detector may have moved their boxes since. */
    take(selected: ImmichFace[]) {
        const isSelected = (face: ImmichFace) =>
            selected.some((other) => isSameFace(face, other));
        const taken = this.faces.filter(isSelected);
        this.faces = this.faces.filter((face) => !isSelected(face));
        const left = new Set(this.faces.map((face) => face.fileID));
        for (const { fileID } of selected)
            if (!left.has(fileID)) this.fileIDs.delete(fileID);
        return taken;
    }

    /** How far other profiles are. */
    get similar() {
        const Pair = z.tuple([z.guid(), z.int()]);
        const pairs = this.record?.similar;
        return Array.isArray(pairs)
            ? pairs.flatMap((pair) => {
                  const { data } = Pair.safeParse(pair);
                  return data ? [data] : [];
              })
            : [];
    }

    /** The portrait the worker made, if the photo it was cut from is shown. */
    portrait(shows: (fileID: number) => boolean): Portrait | undefined {
        if (!this.record) return undefined;
        const { avatar, avatarMime, avatarFileID } = this.record;
        return avatar &&
            (avatarMime == "image/jpeg" || avatarMime == "image/webp") &&
            avatarFileID &&
            shows(avatarFileID)
            ? {
                  fileID: avatarFileID,
                  url: `data:${avatarMime};base64,${avatar}`,
              }
            : undefined;
    }
}

export interface Portrait {
    fileID: number;
    url: string;
}

export type WorkerPersonData = CGroup["data"] & {
    birthDate?: string | undefined;
    email?: string | undefined;
    userID?: number | undefined;
};
type WorkerPerson = CGroup & { data: WorkerPersonData };

const clusterPrefix = "cluster_";
export const clusterIDOf = (id: string) => `${clusterPrefix}${id}`;

/** The profile behind a group. Undefined for a group with a single face. */
export const sourceOf = (clusterID: string) => {
    const id = clusterID.slice(clusterPrefix.length);
    return z.guid().safeParse(id).success ? id : undefined;
};

/** The face behind a group which consists of only this face. */
export const looseFaceOf = (clusterID: string) =>
    faceFromID(clusterID.slice(clusterPrefix.length));

/** Ente's engine and an older worker only say which photo a face is in. */
export const fileIDOf = (faceID: string) => parseInt(faceID);

const push = <K, V>(map: Map<K, V[]>, key: K, value: V) => {
    const values = map.get(key);
    if (values) values.push(value);
    else map.set(key, [value]);
};

const addTo = <K, V>(map: Map<K, Set<V>>, key: K, value: V) => {
    const values = map.get(key);
    if (values) values.add(value);
    else map.set(key, new Set([value]));
};

/**
 * The worker's index in the shape of Ente's own: persons with clusters of
 * faces. This has to follow the same rules as the Android app, see
 * `lib/models/immich_people.dart`.
 */
export class ImmichPeople {
    /** People who have a name or were ignored. */
    persons = new Map<string, WorkerPerson>();
    /** Every group, and every single face which has none. */
    clusters = new Map<string, Set<string>>();
    clusterToPerson = new Map<string, string>();
    faceToCluster = new Map<string, string>();
    faces = new Map<string, ImmichFace>();
    facesByFile = new Map<number, string[]>();
    /** By person ID, or by cluster ID for people without a name. */
    portraits = new Map<string, Portrait>();
    rejections = new Map<string, Set<string>>();
    /** Groups which could be a person, closest first. */
    suggestions = new Map<string, string[]>();

    /** The ID of each group by the ID of any profile merged into it. */
    roots = new Map<string, string>();
    /** The profile the worker found each face for. */
    owners = new Map<string, string>();
    /** What people said about each profile, to undo or change it. */
    edits = new Map<string, Edits>();

    /** When the worker last published something, in microseconds. */
    updatedAt = 0;
    /** Workers before 1.3.74-plus.4 only say which photos a person is in. */
    hasFaces = false;
    private empty = new Set<number>();

    isAnalyzed(fileID: number) {
        return this.facesByFile.has(fileID) || this.empty.has(fileID);
    }

    sourcesOf(root: string) {
        return [...this.roots].flatMap(([id, r]) => (r == root ? [id] : []));
    }

    /** Undefined without an index of the worker. */
    static resolve(rows: LocalUserEntity[], native: CGroup[] = []) {
        const people = new ImmichPeople();
        const { edits } = people;
        const profiles = new Map<string, Profile>();
        const manual = new Set<string>();
        const splits: (Edit & { splitFrom: string; faces: string[] })[] = [];
        const loose: ImmichFace[] = [];
        for (const { data, updatedAt } of rows.toSorted(
            (a, b) =>
                a.updatedAt - b.updatedAt ||
                (a.id < b.id ? -1 : a.id > b.id ? 1 : 0),
        )) {
            const record = PeopleRecord.safeParse(data).data;
            if (!record) continue;
            if (record.kind == "edit") {
                const edit = edits.get(record.sourceId) ?? new Edits();
                edits.set(record.sourceId, edit);
                edit.apply(record, updatedAt, manual);
                if ("splitFrom" in record) {
                    splits.push(record);
                    manual.add(record.sourceId);
                }
                continue;
            }
            people.updatedAt = Math.max(people.updatedAt, updatedAt);
            if (record.kind == "person") {
                profiles.set(
                    record.sourceId,
                    Profile.published(record, updatedAt),
                );
                people.hasFaces ||= Array.isArray(record.faces);
                continue;
            }
            loose.push(...parseFaces(record.faces));
            if (Array.isArray(record.noFaces))
                for (const id of record.noFaces as unknown[])
                    if (typeof id == "number") people.empty.add(id);
        }
        if (!profiles.size) return undefined;
        for (const { sourceId, splitFrom, faces } of splits) {
            const moved = profiles
                .get(splitFrom)
                ?.take(faces.map((id) => faceFromID(id)!));
            if (!moved?.length) continue;
            const profile = profiles.get(sourceId) ?? new Profile(sourceId);
            profile.faces.push(...moved);
            for (const { fileID } of moved) profile.fileIDs.add(fileID);
            profiles.set(sourceId, profile);
        }
        for (const [id, edit] of edits)
            if (edit.created && !profiles.has(id))
                profiles.set(id, new Profile(id));

        people.roots = resolveRoots([...profiles.keys()], edits);
        applySuggestedMerges(profiles, edits, manual, people.roots);
        const included = people.placeFaces(profiles, loose);
        const groups = new Map<string, string[]>();
        for (const [id, root] of people.roots) push(groups, root, id);
        const matches = matchNative(groups, profiles, edits, native);
        for (const [root, sources] of groups) {
            // The profile everything else was merged into comes first.
            sources.sort((a, b) =>
                a == root ? -1 : b == root ? 1 : a < b ? -1 : 1,
            );
            people.addGroup(
                root,
                sources.map((id) => profiles.get(id)!),
                included.get(root) ?? new Map<number, string | undefined>(),
                matches.get(root),
            );
        }
        for (const [id, edit] of edits) {
            const root = people.roots.get(id);
            if (!root) continue;
            for (const rejected of edit.rejected) {
                const other = people.roots.get(rejected);
                if (!other || other == root) continue;
                addTo(people.rejections, root, clusterIDOf(other));
                addTo(people.rejections, other, clusterIDOf(root));
            }
        }
        people.suggest(profiles);
        return people;
    }

    private addFace(face: ImmichFace, clusterID: string) {
        if (this.faces.has(face.id)) return;
        this.faces.set(face.id, face);
        this.faceToCluster.set(face.id, clusterID);
        push(this.facesByFile, face.fileID, face.id);
    }

    /**
     * Finds out which profile or person each face belongs to. Returns the
     * photos that someone added to each group.
     */
    private placeFaces(profiles: Map<string, Profile>, loose: ImmichFace[]) {
        for (const face of loose) this.addFace(face, clusterIDOf(face.id));
        for (const [id, { faces, fileIDs }] of profiles) {
            const own = this.edits.get(id);
            const root = this.edits.get(this.roots.get(id)!);
            const isExcluded = (fileID: number) =>
                own?.excluded.has(fileID) || root?.excluded.has(fileID);
            for (const face of faces) {
                this.addFace(
                    face,
                    clusterIDOf(isExcluded(face.fileID) ? face.id : id),
                );
                this.owners.set(face.id, id);
            }
            // The list of photos is complete even if a face is missing.
            const located = new Set(faces.map((face) => face.fileID));
            for (const fileID of fileIDs) {
                if (located.has(fileID) || isExcluded(fileID)) continue;
                const faceID = `${fileID}_${id}`;
                this.owners.set(faceID, id);
                this.faceToCluster.set(faceID, clusterIDOf(id));
                push(this.facesByFile, fileID, faceID);
            }
        }

        // Photos added by hand. Another profile may have claimed a face since.
        const included = new Map<string, Map<number, string | undefined>>();
        for (const [id, edit] of this.edits) {
            const root = this.roots.get(id);
            if (!root) continue;
            for (const [fileID, edges] of edit.included) {
                const present = this.facesByFile.get(fileID) ?? [];
                if (present.some((faceID) => this.rootOf(faceID) == root))
                    continue;
                let faceID: string | undefined;
                if (edges) {
                    const added = newFace(
                        fileID,
                        edges,
                        0,
                        Math.max(1, present.length),
                    );
                    faceID = present.find((id) => {
                        const face = this.faces.get(id);
                        return face && isSameFace(face, added);
                    });
                    if (!faceID) {
                        this.addFace(added, clusterIDOf(added.id));
                        faceID = added.id;
                    }
                    this.faceToCluster.set(faceID, clusterIDOf(faceID));
                }
                const files =
                    included.get(root) ?? new Map<number, string | undefined>();
                files.set(fileID, faceID);
                included.set(root, files);
            }
        }
        for (const [faceID, clusterID] of this.faceToCluster)
            addTo(this.clusters, clusterID, faceID);
        return included;
    }

    private rootOf(faceID: string) {
        const source = sourceOf(this.faceToCluster.get(faceID)!);
        return source && this.roots.get(source);
    }

    private addGroup(
        root: string,
        sources: Profile[],
        included: Map<number, string | undefined>,
        native: CGroup | undefined,
    ) {
        const edit = this.edits.get(root);
        const edits = sources.flatMap(({ id }) => this.edits.get(id) ?? []);
        const inherited: WorkerPersonData | undefined = native?.data;
        const name =
            edit?.name ?? (sources[0]!.name || (inherited?.name ?? "").trim());
        const isHidden = edit?.hidden ?? false;
        // A merged profile keeps what was known about either one.
        const known = <T>(value: (edit: Edits) => T | undefined) =>
            edits.map(value).find((v) => v !== undefined);

        const portrait = sources
            .map((source) =>
                source.portrait(
                    (fileID) =>
                        !!this.facesByFile
                            .get(fileID)
                            ?.some(
                                (faceID) =>
                                    this.faceToCluster.get(faceID) ==
                                    clusterIDOf(source.id),
                            ),
                ),
            )
            .find((p) => !!p);
        const added = [...included.values()].filter((id) => !!id) as string[];
        // Ente has no person without a name, unless someone ignored them.
        if (!name && !isHidden) {
            // One group, so that a merge is visible before anyone named it.
            const all = new Set<string>();
            for (const id of [...sources.map(({ id }) => id), ...added]) {
                for (const faceID of this.clusters.get(clusterIDOf(id)) ?? [])
                    all.add(faceID);
                this.clusters.delete(clusterIDOf(id));
            }
            if (!all.size) return;
            const clusterID = clusterIDOf(root);
            this.clusters.set(clusterID, all);
            for (const faceID of all) this.faceToCluster.set(faceID, clusterID);
            if (portrait) this.portraits.set(clusterID, portrait);
            return;
        }

        const assigned = [
            ...sources.flatMap(({ id }) => {
                const faces = this.clusters.get(clusterIDOf(id));
                return faces
                    ? [{ id: clusterIDOf(id), faces: [...faces] }]
                    : [];
            }),
            ...added.map((id) => ({ id: clusterIDOf(id), faces: [id] })),
        ];
        const excluded = new Set(edits.flatMap((e) => [...e.excluded]));
        const contact = known((e) => e.contact) ?? inherited;
        const birthday = known((e) => e.birthday);
        this.persons.set(root, {
            id: root,
            updatedAt: Math.max(
                native?.updatedAt ?? 0,
                ...sources.map(({ updatedAt }) => updatedAt),
                ...edits.map(({ updatedAt }) => updatedAt),
            ),
            data: {
                name,
                assigned,
                rejectedFaceIDs: sources.flatMap(({ faces }) =>
                    faces.flatMap(({ id, fileID }) =>
                        excluded.has(fileID) &&
                        !included.has(fileID) &&
                        this.faceToCluster.get(id) == clusterIDOf(id)
                            ? [id]
                            : [],
                    ),
                ),
                manuallyAssigned: [...included].flatMap(([fileID, faceID]) =>
                    faceID ? [] : [fileID],
                ),
                isHidden,
                isPinned:
                    known((e) => e.pinned) ?? inherited?.isPinned ?? false,
                hideFromMemories:
                    known((e) => e.hideFromMemories) ??
                    inherited?.hideFromMemories ??
                    false,
                avatarFaceID: edit?.cover
                    ? (edit.cover.faceID ?? undefined)
                    : this.coverFrom(inherited?.avatarFaceID, root),
                birthDate: birthday
                    ? (birthday.date ?? undefined)
                    : inherited?.birthDate,
                email: contact?.email ?? undefined,
                userID: contact?.userID ?? undefined,
            },
        });
        for (const { id } of assigned) this.clusterToPerson.set(id, root);
        if (portrait) this.portraits.set(root, portrait);
    }

    /** A cover chosen from Ente's own faces, if the worker found the face. */
    private coverFrom(avatarFaceID: string | undefined, root: string) {
        const cover = avatarFaceID && faceFromID(avatarFaceID);
        if (!cover) return undefined;
        return this.facesByFile.get(cover.fileID)?.find((faceID) => {
            const face = this.faces.get(faceID);
            return (
                face && this.rootOf(faceID) == root && isSameFace(face, cover)
            );
        });
    }

    /** Questions like "Is this Anna?" from how close the profiles are. */
    private suggest(profiles: Map<string, Profile>) {
        const best = new Map<string, Map<string, number>>();
        for (const [id, { similar }] of profiles) {
            const a = this.roots.get(id)!;
            for (const [other, distance] of similar) {
                const b = this.roots.get(other);
                if (!b || a == b) continue;
                for (const [person, group] of [
                    [a, b],
                    [b, a],
                ] as const) {
                    const clusterID = clusterIDOf(group);
                    if (
                        (this.persons.get(person)?.data.isHidden ?? true) ||
                        this.persons.has(group) ||
                        (this.clusters.get(clusterID)?.size ?? 0) <
                            smallestSuggestion ||
                        this.rejections.get(person)?.has(clusterID)
                    )
                        continue;
                    const known = best.get(person) ?? new Map<string, number>();
                    best.set(person, known);
                    known.set(
                        clusterID,
                        Math.min(known.get(clusterID) ?? distance, distance),
                    );
                }
            }
        }
        for (const [person, groups] of best) {
            const mine = new Set(
                this.persons
                    .get(person)!
                    .data.assigned.flatMap(({ faces }) => faces.map(fileIDOf)),
            );
            const candidates = [...groups]
                .filter(([clusterID]) => {
                    // Two people in the same photo are not the same person.
                    const files = new Set(
                        [...this.clusters.get(clusterID)!].map(fileIDOf),
                    );
                    const shared = [...files].filter((id) => mine.has(id));
                    return shared.length * 10 <= files.size;
                })
                .sort(([, a], [, b]) => a - b)
                .map(([clusterID]) => clusterID);
            if (candidates.length) this.suggestions.set(person, candidates);
        }
    }
}

const smallestSuggestion = 3;
const minimumSharedPhotos = 5;
const minimumSharedFraction = 0.8;

/**
 * Finds the worker's profile of a person who was already named in Ente, to keep
 * their name, birthday and other details. The same name is enough if nobody
 * else has it. Otherwise nearly all of their photos have to agree, because
 * people who are often together share many photos.
 */
const matchNative = (
    groups: Map<string, string[]>,
    profiles: Map<string, Profile>,
    edits: Map<string, Edits>,
    native: CGroup[],
) => {
    const photos = new Map<string, Set<number>>();
    const byName = new Map<string, string[]>();
    for (const [root, sources] of groups) {
        photos.set(
            root,
            new Set(sources.flatMap((id) => [...profiles.get(id)!.fileIDs])),
        );
        const name = edits.get(root)?.name ?? profiles.get(root)!.name;
        if (name) push(byName, name.toLowerCase(), root);
    }
    const recognized = new Set([...photos.values()].flatMap((ids) => [...ids]));
    const matches = new Map<string, { cgroup: CGroup; score: number }>();
    for (const cgroup of native) {
        const { name, assigned, manuallyAssigned, isHidden } = cgroup.data;
        // Older mobile clients encoded ignored people in the name.
        if (isHidden || !name || name == "(hidden)" || name == "(ignored)")
            continue;
        const namesakes = byName.get(name.trim().toLowerCase()) ?? [];
        let best: { root: string; score: number } | undefined;
        if (namesakes.length == 1) best = { root: namesakes[0]!, score: 2 };
        else {
            const seen = new Set(
                [
                    ...manuallyAssigned,
                    ...assigned.flatMap(({ faces }) => faces.map(fileIDOf)),
                ].filter((id) => recognized.has(id)),
            );
            for (const [root, files] of photos) {
                const shared = [...seen].filter((id) => files.has(id)).length;
                if (
                    shared < minimumSharedPhotos ||
                    shared < seen.size * minimumSharedFraction
                )
                    continue;
                const score = shared / (seen.size + files.size - shared);
                if (!best || score > best.score) best = { root, score };
            }
        }
        if (best && best.score > (matches.get(best.root)?.score ?? 0))
            matches.set(best.root, { cgroup, score: best.score });
    }
    return new Map(
        [...matches].map(([root, { cgroup }]) => [root, cgroup] as const),
    );
};

/**
 * Follow chains once, without recursion. Concurrent merges can form cycles.
 * Resolve the cycle to its smallest ID, excluding the path leading into it.
 */
const resolveRoots = (ids: string[], edits: Map<string, Edits>) => {
    const known = new Set(ids);
    const roots = new Map<string, string>();
    for (const start of ids) {
        if (roots.has(start)) continue;
        const path: string[] = [];
        let next = start;
        while (!roots.has(next) && !path.includes(next)) {
            path.push(next);
            const edit = edits.get(next);
            // Someone ignored this profile on its own, such as elsewhere.
            if (!edit?.mergeInto || edit.hidden || !known.has(edit.mergeInto))
                break;
            next = edit.mergeInto;
        }
        const root =
            roots.get(next) ??
            path.slice(path.indexOf(next)).reduce((a, b) => (a < b ? a : b));
        for (const id of path) roots.set(id, root);
    }
    return roots;
};

/**
 * Only a never-merged unnamed fragment can be moved automatically. Build manual
 * groups first so that merging a combined profile moves its fragments, and use
 * raw file IDs so hiding a photo cannot make two faces seem identical.
 */
const applySuggestedMerges = (
    profiles: Map<string, Profile>,
    edits: Map<string, Edits>,
    manual: Set<string>,
    roots: Map<string, string>,
) => {
    const candidates = new Map<string, string>();
    const occupied = new Map<string, Set<number>>();
    for (const [id, { name, record }] of profiles) {
        const target = record?.suggestedMergeInto;
        if (typeof target != "string" || target == id || manual.has(id))
            continue;
        const root = roots.get(target);
        const edit = edits.get(id);
        if (
            !root ||
            edit?.hidden ||
            (edit?.name ?? name) ||
            edits.get(root)?.rejected.has(id) ||
            edits.get(target)?.rejected.has(id)
        )
            continue;
        candidates.set(id, root);
        occupied.set(root, new Set());
    }
    for (const [id, root] of roots)
        for (const fileID of profiles.get(id)!.fileIDs)
            occupied.get(root)?.add(fileID);
    const overlaps = (id: string, root: string) => {
        const used = occupied.get(root)!;
        return [...profiles.get(id)!.fileIDs].some((id) => used.has(id));
    };
    for (const [id, root] of candidates)
        if (overlaps(id, root)) candidates.delete(id);

    // The candidates are fixed here, so cycles and automatic chains are
    // suppressed independently of the order of the rows. In a conflict between
    // siblings the lexicographically first ID wins on every client.
    for (const id of [...candidates.keys()].sort()) {
        const root = candidates.get(id)!;
        if (candidates.has(root) || overlaps(id, root)) continue;
        roots.set(id, root);
        for (const fileID of profiles.get(id)!.fileIDs)
            occupied.get(root)!.add(fileID);
    }
};
