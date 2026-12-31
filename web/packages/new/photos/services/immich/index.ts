import { ensureMasterKeyFromSession } from "ente-new/photos/services/account-keys";
import { PromiseQueue } from "ente-utils/promise";
import type { PeopleState } from "../ml/people";
import { addUserEntity, pullUserEntities } from "../user-entity";
import { savedEntities, savedLatestUpdatedAt } from "../user-entity/db";
import {
    ImmichEditRecord,
    projectImmichPeople,
    readImmichIndex,
    type ImmichEdit,
    type ImmichIndex,
    type ImmichLibrary,
} from "./people";

export class ImmichPeople {
    private readonly queue = new PromiseQueue<void>();
    private readonly controller = new AbortController();
    private library?: ImmichLibrary;
    private index?: ImmichIndex;
    private cursor?: number;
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
        return this.queue.add(() => this.readCache());
    }

    pull() {
        return this.queue.add(async () =>
            this.sync(await ensureMasterKeyFromSession()),
        );
    }

    edit(...changes: ImmichEdit[]) {
        return this.queue.add(async () => {
            const masterKey = await ensureMasterKeyFromSession();
            const records = changes.map((change) =>
                ImmichEditRecord.parse({ ...change, v: 1, kind: "edit" }),
            );
            try {
                for (const record of records) {
                    this.controller.signal.throwIfAborted();
                    await addUserEntity("immich", record, masterKey);
                }
            } finally {
                // A partially successful bulk edit can still be recovered.
                await this.sync(masterKey);
            }
        });
    }

    private async sync(masterKey: string) {
        this.controller.signal.throwIfAborted();
        const entities = await pullUserEntities(
            "immich",
            masterKey,
            this.controller.signal,
        );
        await this.readCache(entities);
    }

    private async readCache(
        changes?: Awaited<ReturnType<typeof savedEntities>>,
    ) {
        // Other tabs can advance the shared cursor. A zero-length diff alone
        // does not imply the in-memory projection is up to date.
        const cursor = await savedLatestUpdatedAt("immich");
        if (!cursor || (!changes && this.cursor === cursor)) return;
        const entities = changes ?? (await savedEntities("immich"));
        this.controller.signal.throwIfAborted();
        this.index = readImmichIndex(entities);
        this.cursor = cursor;
        this.refresh();
    }

    private refresh() {
        if (!this.index || !this.library) return;
        this.snapshot = projectImmichPeople(this.index, this.library);
        this.onChange();
    }
}
