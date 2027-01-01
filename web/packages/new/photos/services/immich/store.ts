import log from "ente-base/log";
import { batch } from "ente-utils/array";
import { PromiseQueue, wait } from "ente-utils/promise";
import { ensureMasterKeyFromSession } from "../account-keys";
import { pullUserEntities, savedCGroups, type CGroup } from "../user-entity";
import { ImmichPeople, type ImmichEdit } from "./people";
import type { Scenes } from "./scenes";
import {
    isSelfHosted,
    peopleKey,
    postPeopleEdit,
    pullPeople,
    savedCursor,
    savedPeople,
    savedScenes,
} from "./transport";
import { viewPeople, type ImmichLibrary, type ImmichView } from "./view";

const marker = (people: CGroup[]) =>
    JSON.stringify(people.map(({ id, updatedAt }) => [id, updatedAt]));

/** Days in which new photos may wait for the worker. */
const patience = 14;

/**
 * What the trusted worker recognized, kept up to date through the encrypted
 * entities of Ente's server. Nothing here connects to the worker itself.
 */
export class ImmichStore {
    private readonly queue = new PromiseQueue<void>();
    private readonly controller = new AbortController();
    private library?: ImmichLibrary;
    private cursor?: string;
    /** Which of Ente's own people the current ones include. */
    private native?: string;
    /** Called whenever the people or the photos change. */
    onChange?: () => void;
    /** Undefined until the worker published people. */
    people?: ImmichPeople;
    /** The same in the photos shown right now. */
    view?: ImmichView;
    scenes: Scenes = new Map();

    /** Resolves once nothing can write to this device anymore. */
    async stop() {
        this.controller.abort();
        this.people = undefined;
        this.library = undefined;
        this.view = undefined;
        this.scenes = new Map();
        await Promise.race([
            this.queue.add(() => Promise.resolve()),
            wait(5000),
        ]);
    }

    setLibrary(library: ImmichLibrary) {
        this.library = library;
        this.refresh();
    }

    loadSaved() {
        return this.queue.add(async () => {
            if (await isSelfHosted())
                await this.read({ cursor: await savedCursor() });
        });
    }

    pull() {
        return this.queue.add(async () => {
            if (!(await isSelfHosted())) return;
            const { signal } = this.controller;
            const key = await peopleKey(signal);
            if (!key) return;
            await this.sync(key);
            if (!this.people) return;
            // The names and other details from before the worker.
            try {
                await pullUserEntities(
                    "cgroup",
                    await ensureMasterKeyFromSession(),
                );
            } catch (e) {
                log.warn("Could not update Ente's own people", e);
            }
            if (this.native != marker(await savedCGroups()))
                await this.resolve(await savedPeople());
        });
    }

    /** Saves corrections, and shows them before returning. */
    save(edits: (people: ImmichPeople) => ImmichEdit[]) {
        return this.queue.add(async () => {
            const { signal } = this.controller;
            signal.throwIfAborted();
            if (!this.people || !(await isSelfHosted()))
                throw new Error("People index unavailable");
            const changes = edits(this.people);
            if (!changes.length) return;
            const key = await peopleKey(signal);
            if (!key) throw new Error("Missing user entity key");
            try {
                // All changes are for a different profile, photo or detail,
                // so their order does not matter.
                for (const group of batch(changes, 8)) {
                    const results = await Promise.allSettled(
                        group.map((change) =>
                            postPeopleEdit(change, key, signal),
                        ),
                    );
                    for (const result of results)
                        if (result.status == "rejected") throw result.reason;
                }
            } finally {
                // A partially successful bulk edit can still be recovered.
                await this.sync(key);
            }
        });
    }

    /**
     * Whether new photos have waited for so long that the worker must be gone.
     * Until then this device leaves the recognition to it.
     */
    isAbandoned() {
        const { people, view } = this;
        if (!people?.hasFaces || !view) return false;
        const deadline = (Date.now() - patience * 24 * 60 * 60 * 1000) * 1000;
        // It can skip a few photos, for example if they are damaged.
        let waiting = 0;
        for (const { id, updationTime } of view.files.values())
            if (
                updationTime > people.updatedAt &&
                updationTime < deadline &&
                !people.isAnalyzed(id) &&
                ++waiting == 10
            )
                return true;
        return false;
    }

    private async sync(key: string) {
        this.controller.signal.throwIfAborted();
        await this.read(await pullPeople(key, this.controller.signal));
    }

    private async read({
        cursor,
        entities,
        scenes,
    }: Awaited<ReturnType<typeof pullPeople>>) {
        // Other tabs may have advanced the shared cursor, even when no new
        // rows were fetched here. The boundary also captures timestamp ties.
        if (!cursor || this.cursor === JSON.stringify(cursor)) return;
        const rows = entities ?? (await savedPeople());
        scenes ??= await savedScenes();
        this.controller.signal.throwIfAborted();
        this.scenes = scenes;
        await this.resolve(rows);
        this.cursor = JSON.stringify(cursor);
    }

    private async resolve(rows: Awaited<ReturnType<typeof savedPeople>>) {
        const native = await savedCGroups();
        this.controller.signal.throwIfAborted();
        this.native = marker(native);
        this.people = ImmichPeople.resolve(rows, native);
        this.refresh();
    }

    private refresh() {
        if (!this.library || (!this.people && !this.view)) return;
        this.view = this.people && viewPeople(this.people, this.library);
        this.onChange?.();
    }
}
