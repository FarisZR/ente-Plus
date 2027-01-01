import { batch } from "ente-utils/array";
import { PromiseQueue } from "ente-utils/promise";
import type { PeopleState } from "../ml/people";
import {
    projectImmichPeople,
    readImmichIndex,
    type ImmichEdit,
    type ImmichIndex,
    type ImmichLibrary,
} from "./people";
import {
    isSelfHosted,
    peopleKey,
    postPeopleEdit,
    pullPeople,
    savedCursor,
    savedPeople,
} from "./transport";

export class ImmichPeople {
    private readonly queue = new PromiseQueue<void>();
    private readonly controller = new AbortController();
    private library?: ImmichLibrary;
    private index?: ImmichIndex;
    private cursor?: string;
    snapshot?: PeopleState;

    constructor(private readonly onChange: () => void) {}

    stop() {
        this.controller.abort();
        this.index = undefined;
        this.library = undefined;
        this.snapshot = undefined;
    }

    setLibrary(library: ImmichLibrary) {
        this.library = library;
        this.refresh();
    }

    loadSaved() {
        return this.queue.add(async () => {
            if (await isSelfHosted())
                await this.readCache({ cursor: await savedCursor() });
        });
    }

    pull() {
        return this.queue.add(async () => {
            if (!(await isSelfHosted())) return;
            const key = await peopleKey(this.controller.signal);
            if (key) await this.sync(key);
        });
    }

    edit(...changes: ImmichEdit[]) {
        return this.queue.add(async () => {
            const signal = this.controller.signal;
            signal.throwIfAborted();
            if (
                !(await isSelfHosted()) ||
                changes.some(
                    (change) => !this.index?.people.has(change.sourceId),
                )
            )
                throw new Error("Enhanced profile is unavailable");
            const key = await peopleKey(signal);
            if (!key) throw new Error("Missing user entity key");
            try {
                // Every change in a bulk edit is for a different profile or
                // photo, so their order does not matter.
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

    private async sync(key: string) {
        this.controller.signal.throwIfAborted();
        await this.readCache(await pullPeople(key, this.controller.signal));
    }

    private async readCache({
        cursor,
        entities,
    }: Awaited<ReturnType<typeof pullPeople>>) {
        // Other tabs may have advanced the shared cursor, even when no new
        // rows were fetched here. The boundary also captures timestamp ties.
        if (!cursor || this.cursor === JSON.stringify(cursor)) return;
        const rows = entities ?? (await savedPeople());
        this.controller.signal.throwIfAborted();
        const index = readImmichIndex(rows);
        this.index = index.people.size ? index : undefined;
        this.cursor = JSON.stringify(cursor);
        this.refresh();
    }

    private refresh() {
        if (!this.library || (!this.index && !this.snapshot)) return;
        this.snapshot = this.index
            ? projectImmichPeople(this.index, this.library)
            : undefined;
        this.onChange();
    }
}
