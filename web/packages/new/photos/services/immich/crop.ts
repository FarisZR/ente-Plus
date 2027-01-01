import { blobCache } from "ente-base/blob-cache";
import log from "ente-base/log";
import { downloadManager } from "ente-gallery/services/download";
import type { EnteFile } from "ente-media/file";
import { FileType } from "ente-media/file-type";
import { PromiseQueue } from "ente-utils/promise";
import { fetchRenderableEnteFileBlob } from "../ml/blob";
import { extractFaceCrop } from "../ml/crop";
import { faceBox, faceFromID } from "./people";

/** In pixels. Smaller faces in a thumbnail look too blurry. */
const minimumFaceSize = 40;

// Showing many small faces must not download all of their photos at once.
const originals = Array.from({ length: 4 }, () => new PromiseQueue<Blob>());
let nextQueue = 0;

/**
 * Cuts a face out which the worker found, mostly from the thumbnail. Undefined
 * if the worker did not say where the face is.
 */
export const workerFaceCrop = async (faceID: string, file: EnteFile) => {
    const face = faceFromID(faceID);
    if (!face) return undefined;
    const cache = await blobCache("face-crops");
    const cached = await cache.get(faceID);
    if (cached) return cached;

    const box = faceBox(face);
    const cropFrom = async (
        image: Blob,
        isEnough: (size: number) => boolean,
    ) => {
        const bitmap = await createImageBitmap(image);
        try {
            const size = Math.min(
                box.width * bitmap.width,
                box.height * bitmap.height,
            );
            return isEnough(size)
                ? await extractFaceCrop(bitmap, box)
                : undefined;
        } finally {
            bitmap.close();
        }
    };
    const thumbnail = await downloadManager.thumbnailData(file);
    const fromThumbnail = (isEnough: (size: number) => boolean) =>
        thumbnail && cropFrom(new Blob([thumbnail]), isEnough);

    const isVideo = file.metadata.fileType == FileType.video;
    let crop = await fromThumbnail(
        (size) => isVideo || size >= minimumFaceSize,
    );
    if (!crop) {
        try {
            const original = await originals[
                nextQueue++ % originals.length
            ]!.add(() => fetchRenderableEnteFileBlob(file));
            crop = await cropFrom(original, () => true);
        } catch (e) {
            // Such as a RAW photo which the browser cannot show.
            log.warn(`Using the thumbnail for face ${faceID}`, e);
            crop = await fromThumbnail(() => true);
        }
    }
    if (crop) await cache.put(faceID, crop);
    return crop;
};
