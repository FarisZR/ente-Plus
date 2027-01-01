import { z } from "zod";
import type { CLIPMatches } from "../ml/worker-types";
import { indexNamespace } from "./people";

/**
 * Names the worker's model and the way its values are published. Codes of
 * another one cannot be compared with these.
 */
const sceneModel = "siglip2-so400m-384.1";
const dimensions = 511;

/** What up to a hundred photos show, by the ID of the worker's record. */
export type Scenes = Map<string, SceneRecord>;
interface SceneRecord {
    fileIDs: number[];
    /** The direction of each photo, one after the other. */
    vectors: Int8Array;
}

const ScenesRecord = z.looseObject({
    namespace: z.literal(indexNamespace),
    v: z.literal(1),
    kind: z.literal("scenes"),
    model: z.literal(sceneModel),
    fileIDs: z.int().positive().array(),
    vectors: z.base64(),
});

export const decodeScenes = (record: unknown): SceneRecord | undefined => {
    const { data } = ScenesRecord.safeParse(record);
    if (!data) return undefined;
    const vectors = Int8Array.from(atob(data.vectors), (c) => c.charCodeAt(0));
    return vectors.length == data.fileIDs.length * dimensions
        ? { fileIDs: data.fileIDs, vectors }
        : undefined;
};

/** Selects as well as the cutoff which Ente uses with its own model. */
const minimumSimilarity = 0.065;

/** The photos which show what this text says, as understood by the model. */
export const sceneMatches = (
    scenes: Scenes,
    text: Float32Array,
): CLIPMatches => {
    if (text.length != dimensions) throw new Error("Unexpected search model");
    const textNorm = Math.hypot(...text);
    const matches: CLIPMatches = new Map();
    for (const { fileIDs, vectors } of scenes.values()) {
        for (const [i, fileID] of fileIDs.entries()) {
            let dot = 0;
            let squares = 0;
            for (let j = 0, k = i * dimensions; j < dimensions; j++, k++) {
                const value = vectors[k]!;
                dot += value * text[j]!;
                squares += value * value;
            }
            const similarity = dot / (Math.sqrt(squares) * textNorm);
            if (similarity >= minimumSimilarity)
                matches.set(fileID, similarity);
        }
    }
    return matches;
};
