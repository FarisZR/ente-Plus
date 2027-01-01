/**
 * What the trusted worker recognized, in the place of what Ente's desktop app
 * finds itself. `ml/index.ts` asks here first, and then every screen of Ente
 * works with it. Nothing here does anything without an index of the worker.
 */

import { isDesktop } from "ente-base/app";
import log from "ente-base/log";
import { downloadManager } from "ente-gallery/services/download";
import type { EnteFile } from "ente-media/file";
import { v4 as uuidv4 } from "uuid";
import { savedIndexedFileIDs } from "../ml/db";
import type {
    CGroupPerson,
    Person,
    PersonSuggestionUpdates,
} from "../ml/people";
import type { CGroup } from "../user-entity";
import { workerFaceCrop } from "./crop";
import {
    mergePeopleEdits,
    newPersonEdits,
    removePhotosEdits,
    suggestionEdits,
} from "./edits";
import { sourceOf } from "./people";
import { stopSceneSearch, textEmbeddingInBrowser } from "./scene-text";
import * as scenes from "./scenes";
import { ImmichStore } from "./store";
import * as view from "./view";

export let store = new ImmichStore();

export const onChange = (listener: () => void) => {
    store.onChange = listener;
};

export const load = () => store.loadSaved();

export const pull = () => store.pull();

export const setLibrary = (library: view.ImmichLibrary) =>
    store.setLibrary(library);

export const stop = async () => {
    const stopped = store.stop();
    store = new ImmichStore();
    _faceCrops.clear();
    stopSceneSearch();
    await stopped;
};

/** Whether there are people which the worker recognized. */
export const isActive = () => !!store.people;

/** Whether this device leaves new photos to the worker. */
export const isInCharge = () => isActive() && !store.isAbandoned();

export const peopleState = () => store.view?.state;

export const progress = () => {
    const fileIDs = [...(store.view?.files.keys() ?? [])];
    return {
        nSyncedFiles: fileIDs.filter((id) => store.people?.isAnalyzed(id))
            .length,
        nTotalFiles: fileIDs.length,
    };
};

// People

/** The faces in a photo, best first. Undefined without the worker. */
export const faceIndex = (fileID: number) => {
    const { people } = store;
    if (!people) return undefined;
    const faceIDs = view.bestFaces(
        people,
        people.facesByFile.get(fileID) ?? [],
    );
    return { faces: faceIDs.map((faceID, i) => ({ faceID, score: -i })) };
};

const _faceCrops = new Map<string, Promise<string | undefined>>();

export const faceCrop = async (faceID: string, file: EnteFile) => {
    const portrait = store.view?.portraits.get(faceID);
    if (portrait) return portrait;
    let crop = _faceCrops.get(faceID);
    if (!crop) {
        crop = workerFaceCrop(faceID, file)
            .then((blob) =>
                blob
                    ? URL.createObjectURL(blob)
                    : downloadManager.renderableThumbnailURL(file),
            )
            .catch((e: unknown) => {
                log.warn(`Could not show face ${faceID}`, e);
                _faceCrops.delete(faceID);
                return undefined;
            });
        _faceCrops.set(faceID, crop);
    }
    return crop;
};

export const suggestionsAndChoices = ({ id }: CGroupPerson) =>
    store.people && store.view
        ? view.suggestionsAndChoices(store.people, store.view, id)
        : undefined;

export const applySuggestions = (
    { id }: CGroup,
    updates: PersonSuggestionUpdates,
) => store.save((people) => suggestionEdits(people, id, updates));

export const ignorePeople = (ignored: Person[]) =>
    store.save((people) =>
        ignored.flatMap((person) =>
            person.type == "cgroup"
                ? [{ sourceId: person.id, hidden: true }]
                : newPersonEdits(
                      people,
                      { isHidden: true },
                      person.cluster.id,
                      uuidv4,
                  )[1],
        ),
    );

/** Makes one person out of several. Returns the ID of the kept one. */
export const mergePeople = async (targetID: string, otherIDs: string[]) => {
    let result = targetID;
    await store.save((people) => {
        const [id, edits] = mergePeopleEdits(
            people,
            targetID,
            otherIDs,
            uuidv4,
        );
        result = id;
        return edits;
    });
    return result;
};

/** Not for a single face, which has no profile to leave. */
export const canRemoveFilesFrom = (personID: string | undefined) =>
    !!personID &&
    !!store.people &&
    (store.people.persons.has(personID) || !!sourceOf(personID));

/** For photos which do not show this person. */
export const removeFilesFromPerson = (personID: string, fileIDs: number[]) =>
    store.save((people) => removePhotosEdits(people, personID, fileIDs));

// Scenes

/** How much of the photos known to this device the worker has to know too. */
const enough = 0.9;

export const hasScenes = () => store.scenes.size > 0;

const hasEnoughScenes = async () => {
    if (!store.scenes.size) return false;
    if (!isDesktop) return true;
    const files = store.view?.files;
    if (!files) return false;
    const native = (await savedIndexedFileIDs()).filter((id) => files.has(id));
    const known = [...store.scenes.values()]
        .flatMap(({ fileIDs }) => fileIDs)
        .filter((id) => files.has(id));
    return known.length >= native.length * enough;
};

/**
 * The photos which show what this text says. Undefined if this device has to
 * search in its own index, such as until the model for the text is there.
 */
export const sceneMatches = async (
    text: string,
    embed: (
        text: string,
    ) => Promise<Float32Array | undefined> = textEmbeddingInBrowser,
) => {
    if (!(await hasEnoughScenes())) return undefined;
    const embedding = await embed(text);
    return embedding && scenes.sceneMatches(store.scenes, embedding);
};
