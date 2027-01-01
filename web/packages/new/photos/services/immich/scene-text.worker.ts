import { expose } from "comlink";
import { logUnhandledErrorsAndRejectionsInWorker } from "ente-base/log-web";
import { SceneWords, tokenCount } from "./scene-words";

/**
 * Runs the text half of the worker's model in a browser. The model and its
 * runtime are files of the website, which only the Docker image contains.
 */
const files = new URL("/scene-text/", self.location.origin);

interface Runtime {
    env: { wasm: { numThreads: number; wasmPaths: string } };
    Tensor: new (type: "int32", data: Int32Array, dims: number[]) => unknown;
    InferenceSession: {
        create: (
            model: Uint8Array,
            options: { externalData: { path: string; data: Uint8Array }[] },
        ) => Promise<{
            inputNames: string[];
            outputNames: string[];
            run: (
                input: Record<string, unknown>,
            ) => Promise<Record<string, { data: Float32Array }>>;
        }>;
    };
}

const isPage = (res: Response) =>
    res.headers.get("Content-Type")?.startsWith("text/html");

/** The browser does not keep a file of this size on its own. */
const fetchFile = async (name: string) => {
    const url = new URL(name, files).href;
    const download = async () => {
        const res = await fetch(url);
        // The website answers with its start page for a missing file.
        if (!res.ok || isPage(res))
            throw new Error(`This server does not have ${name}`);
        return res;
    };
    try {
        const cache = await caches.open("scene-text");
        const cached = await cache.match(url);
        if (cached) return cached;
        await cache.put(url, await download());
        return (await cache.match(url)) ?? (await download());
    } catch {
        // Not enough space, or a private window.
        return download();
    }
};

const fetchBytes = async (name: string) =>
    new Uint8Array(await (await fetchFile(name)).arrayBuffer());

const load = async () => {
    const words = new SceneWords(
        await (await fetchFile("siglip2-words.txt")).text(),
    );
    const modelName = "siglip2-so400m-text-q4.onnx";
    const model = await fetchBytes(modelName);
    const weights = await fetchBytes(`${modelName}.data`);

    const runtime = new URL("ort.wasm.min.mjs", files).href;
    const { env, InferenceSession, Tensor } = (await import(
        /* webpackIgnore: true */ runtime
    )) as Runtime;
    env.wasm.wasmPaths = files.href;
    // Half of the virtual cores are usually real ones.
    env.wasm.numThreads = self.crossOriginIsolated
        ? Math.min(8, Math.ceil(navigator.hardwareConcurrency / 2))
        : 1;
    const session = await InferenceSession.create(model, {
        externalData: [{ path: `${modelName}.data`, data: weights }],
    });
    return async (text: string) => {
        const ids = new Tensor("int32", words.tokenize(text), [1, tokenCount]);
        const output = await session.run({ [session.inputNames[0]!]: ids });
        return output[session.outputNames[0]!]!.data;
    };
};

export class SceneTextWorker {
    private model: ReturnType<typeof load> | undefined;

    async embed(text: string) {
        this.model ??= load();
        return (await this.model)(text);
    }
}

expose(SceneTextWorker);

logUnhandledErrorsAndRejectionsInWorker();
