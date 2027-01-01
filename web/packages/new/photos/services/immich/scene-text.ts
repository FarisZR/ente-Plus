import log from "ente-base/log";
import { ComlinkWorker } from "ente-base/worker/comlink-worker";
import { useSyncExternalStore } from "react";
import type { SceneTextWorker } from "./scene-text.worker";

// Understanding a typed search takes a browser a few seconds, and much longer
// the first time, when it downloads the model. The search shows everything else
// meanwhile, and runs again when `version` changes.

interface Status {
    isPending: boolean;
    version: number;
}

const idleStatus: Status = { isPending: false, version: 1 };
let _status = idleStatus;
const _listeners = new Set<() => void>();

const setStatus = (status: Partial<Status>) => {
    _status = { ..._status, ...status };
    _listeners.forEach((listener) => listener());
};

export const useSceneSearchStatus = () =>
    useSyncExternalStore(
        (listener) => {
            _listeners.add(listener);
            return () => void _listeners.delete(listener);
        },
        () => _status,
        () => idleStatus,
    );

let _worker: ComlinkWorker<typeof SceneTextWorker> | undefined;
let _isUnavailable = false;
let _stopTimeout: ReturnType<typeof setTimeout> | undefined;
const _embeddings = new Map<string, Float32Array>();

/** Only the latest text matters while someone is typing. */
let _next: string | undefined;
let _isRunning = false;

const run = async () => {
    if (_isRunning) return;
    _isRunning = true;
    clearTimeout(_stopTimeout);
    setStatus({ isPending: true });
    try {
        while (_next !== undefined) {
            const text = _next;
            _next = undefined;
            _worker ??= new ComlinkWorker<typeof SceneTextWorker>(
                "scene-text",
                new Worker(new URL("scene-text.worker.ts", import.meta.url)),
            );
            const worker = await _worker.remote;
            _embeddings.set(text, await worker.embed(text));
        }
    } catch (e) {
        log.warn("Could not search in what photos show", e);
        _isUnavailable = true;
        stopSceneSearch();
    }
    _isRunning = false;
    // The model takes half a gigabyte of memory.
    _stopTimeout = setTimeout(stopSceneSearch, 5 * 60 * 1000);
    setStatus({ isPending: false, version: _status.version + 1 });
};

export const stopSceneSearch = () => {
    _next = undefined;
    _worker?.terminate();
    _worker = undefined;
    // A terminated worker never answers.
    _isRunning = false;
    if (_status.isPending) setStatus({ isPending: false });
};

/** Too much for phones, and for a connection that is meant to save data. */
const isCapable = () => {
    const { connection, userAgent, maxTouchPoints } = navigator as Navigator & {
        connection?: { saveData?: boolean };
    };
    return !(
        connection?.saveData ||
        /Android|iPhone|iPad|Mobile/i.test(userAgent) ||
        (userAgent.includes("Macintosh") && maxTouchPoints > 1)
    );
};

const shortest = 3;

/** Undefined at first. Ask again when the status changes. */
export const textEmbeddingInBrowser = (text: string) => {
    const embedding = _embeddings.get(text);
    if (
        !embedding &&
        !_isUnavailable &&
        text.length >= shortest &&
        isCapable()
    ) {
        _next = text;
        void run();
    }
    return Promise.resolve(embedding);
};
