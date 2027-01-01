import type { Page, Response } from "@playwright/test";
import {
    decryptBlobBytes,
    decryptBox,
    encryptBlob,
    encryptBox,
    generateBlobOrStreamKey,
} from "ente-base/crypto/libsodium";
import type { EncryptedBoxB64 } from "ente-base/crypto/types";
import { randomUUID } from "node:crypto";
import { createAccount, signUp } from "../../../e2e/fixtures/account";
import { expect, test } from "../../../e2e/fixtures/test";
import { signInWithPQToken } from "./account";

const profileName = "Mira Chen";
const button = (page: Page, name: string) =>
    page.getByRole("button", { name, exact: true });
const thumbnails = (page: Page) =>
    page.locator('.photo-list input[type="checkbox"] + img').locator("..");

// Generate a few distinct photos so this exercise needs no private media or
// network service beyond the disposable Museum and its local object storage.
const uploadPhotos = async (page: Page) => {
    await button(page, "Albums").click();
    const albums = page.getByRole("navigation", { name: "Albums" });
    await albums.getByRole("button", { name: "New album" }).click();
    const dialog = page.getByRole("dialog", { name: "New album" });
    await dialog.getByRole("textbox", { name: "Album name" }).fill("Portraits");
    await dialog.getByRole("button", { name: "Create", exact: true }).click();
    await expect(dialog).toBeHidden();

    const photos = await page.evaluate(() => {
        const canvas = document.createElement("canvas");
        canvas.width = canvas.height = 96;
        const ctx = canvas.getContext("2d")!;
        return ["coral", "royalblue", "seagreen", "gold", "orchid", "teal"].map(
            (color) => {
                ctx.fillStyle = color;
                ctx.fillRect(0, 0, canvas.width, canvas.height);
                return canvas.toDataURL("image/jpeg").split(",")[1]!;
            },
        );
    });
    const uploads: Response[] = [];
    const capture = (response: Response) => {
        if (
            new URL(response.url()).pathname === "/files" &&
            response.request().method() === "POST" &&
            response.ok()
        )
            uploads.push(response);
    };
    page.on("response", capture);
    await button(page, "Upload").click();
    const chooser = page.waitForEvent("filechooser");
    await button(page, "Files").click();
    await (
        await chooser
    ).setFiles(
        photos.map((image, index) => ({
            name: `portrait-${index}.jpg`,
            mimeType: "image/jpeg",
            buffer: Buffer.from(image, "base64"),
        })),
    );
    await page
        .getByRole("dialog")
        .getByRole("button", { name: /^Portraits\b/ })
        .click();
    await button(page, "Start upload").click();
    await page
        .getByText("Upload complete", { exact: true })
        .locator("../..")
        .getByRole("button", { name: "Close", exact: true })
        .click();
    page.off("response", capture);
    expect(uploads).toHaveLength(photos.length);
    const ids = await Promise.all(
        uploads.map(
            async (response) => ((await response.json()) as { id: number }).id,
        ),
    );
    return { ids, avatar: photos[0]! };
};

// Exercise the real key, UTF-8 JSON, blob encryption and user-entity endpoints. The
// fixture acts as the worker for this test account, with no ML model dependency.
const worker = async (page: Page, initial: Response) => {
    const headers = initial.request().headers();
    const options = {
        headers: {
            "X-Auth-Token": headers["x-auth-token"]!,
            "X-Client-Package": headers["x-client-package"]!,
        },
        failOnStatusCode: true,
    };
    const api = new URL(initial.url()).origin;
    const session = await page.evaluate(
        () =>
            JSON.parse(
                sessionStorage.getItem("encryptionKey")!,
            ) as EncryptedBoxB64 & { key: string },
    );
    const masterKey = await decryptBox(session, session.key);
    const key = await generateBlobOrStreamKey();
    const box = await encryptBox(key, masterKey);
    await page.request.post(`${api}/user-entity/key/ensure`, {
        ...options,
        data: {
            type: "person",
            encryptedKey: box.encryptedData,
            header: box.nonce,
        },
    });
    // The worker only starts after someone agreed to machine learning.
    await page.request.post(`${api}/remote-store/update`, {
        ...options,
        data: { key: "faceSearchEnabled", value: "true" },
    });

    const publish = async (record: object, id?: string) => {
        const blob = await encryptBlob(
            Buffer.from(JSON.stringify({ v: 1, ...record })),
            key,
        );
        const response = await page.request.fetch(`${api}/user-entity/entity`, {
            ...options,
            method: id ? "PUT" : "POST",
            data: {
                type: "person",
                id,
                encryptedData: blob.encryptedData,
                header: blob.decryptionHeader,
            },
        });
        return id ?? ((await response.json()) as { id: string }).id;
    };
    const publishPerson = (
        sourceId: string,
        fileIDs: number[],
        fields: object = {},
        id?: string,
    ) =>
        publish(
            {
                namespace: "ente-plus.people",
                kind: "person",
                sourceId,
                name: "",
                fileIDs,
                avatar: "",
                avatarMime: "",
                faces: fileIDs.map((fileID) => [
                    fileID,
                    [20000, 20000, 70000, 80000],
                    90,
                    1,
                    0,
                ]),
                ...fields,
            },
            id,
        );
    /** Edits without the fields that all of them have. */
    const readEdits = async () => {
        const response = await page.request.get(
            `${api}/user-entity/entity/diff`,
            {
                ...options,
                params: { type: "person", sinceTime: 0, limit: 500 },
            },
        );
        const { diff } = (await response.json()) as {
            diff: { encryptedData: string; header: string }[];
        };
        const rows = await Promise.all(
            diff.map(async ({ encryptedData, header }) => {
                const data = await decryptBlobBytes(
                    { encryptedData, decryptionHeader: header },
                    key,
                );
                return JSON.parse(new TextDecoder().decode(data)) as Record<
                    string,
                    unknown
                >;
            }),
        );
        return rows.flatMap(({ v, namespace, kind, ...change }) =>
            v === 1 && namespace === "ente-plus.people" && kind === "edit"
                ? [change]
                : [],
        );
    };
    return { publish, publishPerson, readEdits };
};

// A stand-in for the half a gigabyte with which the browser understands a
// search. It always looks for the first direction of `vectors` below.
const serveSceneModel = async (page: Page) => {
    const words = [
        "<pad>",
        "<eos>",
        ...Array.from({ length: 256 }, (_, byte) =>
            byte == 9
                ? "\t"
                : `<0x${byte.toString(16).toUpperCase().padStart(2, "0")}>`,
        ),
    ];
    const runtime = `
        export const env = { wasm: {} };
        export class Tensor {}
        export const InferenceSession = {
            create: async () => ({
                inputNames: ["ids"],
                outputNames: ["direction"],
                run: async () => ({
                    direction: {
                        data: Float32Array.from({ length: 511 }, (_, i) =>
                            i ? 0 : 1,
                        ),
                    },
                }),
            }),
        };`;
    await page.context().route("**/scene-text/**", (route) => {
        const { pathname } = new URL(route.request().url());
        return pathname.endsWith(".mjs")
            ? route.fulfill({ contentType: "text/javascript", body: runtime })
            : route.fulfill({
                  contentType: "application/octet-stream",
                  body: words.join("\n") + "\n",
              });
    });
};

const vectors = (directions: number[]) => {
    const values = Buffer.alloc(511 * directions.length);
    for (const [i, direction] of directions.entries())
        values[i * 511 + direction] = 127;
    return values.toString("base64");
};

test("a worker's people and scenes work in Ente's screens, for every device", async ({
    page,
    browser,
    baseURL,
}) => {
    const account = createAccount();
    const [initial] = await Promise.all([
        page.waitForResponse((response) => {
            const url = new URL(response.url());
            return (
                url.pathname === "/user-entity/key" &&
                url.searchParams.get("type") === "person"
            );
        }),
        signUp(page, account).then(() =>
            button(page, "Continue with 10 GB plan").click(),
        ),
    ]);
    expect(initial.request().method()).toBe("GET");
    expect(initial.status()).toBe(404);
    await expect(button(page, "People")).toHaveCount(0);

    const { ids, avatar } = await uploadPhotos(page);
    const { publish, publishPerson, readEdits } = await worker(page, initial);
    const [mira, similar, other] = [randomUUID(), randomUUID(), randomUUID()];
    const portrait = { avatar, avatarMime: "image/jpeg", avatarFileID: ids[0] };
    const workerID = await publishPerson(mira, ids.slice(0, 2), portrait);
    await publishPerson(similar, ids.slice(2, 5), { similar: [[mira, 400]] });
    await publishPerson(other, [ids[5]!]);
    await publish({
        namespace: "ente-plus.index",
        kind: "scenes",
        model: "siglip2-so400m-384.1",
        fileIDs: ids,
        vectors: vectors([0, 1, 2, 3, 4, 0]),
    });

    await page.goto("/gallery");
    await button(page, "People").click();
    const unnamed = page.getByRole("button", { name: /^2 photos/ });
    await expect(unnamed.locator("img")).toHaveAttribute(
        "src",
        `data:image/jpeg;base64,${avatar}`,
    );
    await unnamed.click();
    await expect(thumbnails(page)).toHaveCount(2);
    await button(page, "Add a name").first().click();
    const nameDialog = page.getByRole("dialog", { name: "New person" });
    await nameDialog.getByRole("textbox").fill(profileName);
    await nameDialog.getByRole("button", { name: "Add", exact: true }).click();
    await expect(nameDialog).toBeHidden();
    await expect
        .poll(readEdits)
        .toEqual([{ sourceId: mira, name: profileName }]);

    // Ente's own question about similar faces.
    await button(page, "More options").click();
    await page.getByRole("menuitem", { name: "Review suggestions" }).click();
    const review = page.getByRole("dialog", { name: "Review suggestions" });
    await review.getByRole("button", { name: "Yes", exact: true }).click();
    await review.getByRole("button", { name: "Save", exact: true }).click();
    await expect(review).toBeHidden();
    await expect(thumbnails(page)).toHaveCount(5);
    expect((await readEdits()).at(-1)).toEqual({
        sourceId: similar,
        mergeInto: mira,
    });

    // The worker found them in the same photos again, without the name.
    await publishPerson(mira, ids.slice(0, 2), portrait, workerID);
    const second = await browser.newPage({ baseURL });
    try {
        await serveSceneModel(second);
        await signInWithPQToken(second, account);
        await expect(button(second, "People")).toBeVisible();
        await button(second, "Search").click();
        const search = second.getByRole("combobox", { name: "Search" });
        await search.fill(profileName);
        await second.getByRole("option", { name: /Mira Chen/ }).click();
        await expect(thumbnails(second)).toHaveCount(5);
        await thumbnails(second).first().click({ button: "right" });
        await second
            .getByRole("menuitem", { name: "Remove from person" })
            .click();
        await second
            .getByRole("dialog")
            .getByRole("button", { name: "Remove", exact: true })
            .click();
        await expect(thumbnails(second)).toHaveCount(4);

        await button(second, "Search").click();
        await search.fill("sunset");
        await second.getByRole("option", { name: /sunset/ }).click();
        await expect(thumbnails(second)).toHaveCount(2);

        // A reload with the index endpoint unavailable uses the synced cache.
        let blocked = false;
        await second.route("**/user-entity/**", (route) => {
            const url = new URL(route.request().url());
            if (url.searchParams.get("type") !== "person")
                return route.continue();
            blocked = true;
            return route.abort();
        });
        await second.goto("/gallery");
        await button(second, "People").click();
        const named = (count: number) =>
            second.getByRole("button", {
                name: new RegExp(`^Mira Chen.*${count} photo`),
            });
        await expect(named(4)).toBeVisible();
        await expect.poll(() => blocked).toBe(true);
        await second.unroute("**/user-entity/**");
    } finally {
        await second.close();
    }

    // Everything arrives on the first device as well.
    await page.goto("/gallery");
    await button(page, "People").click();
    const person = (name: RegExp) => page.getByRole("button", { name });
    await expect(person(/^Mira Chen.*4 photos/)).toBeVisible();
    await button(page, "Show more faces").click();
    // The photo that was removed is a face without a profile.
    const single = person(/^1 photo/);
    await expect(single).toHaveCount(2);

    await single.first().click({ modifiers: ["ControlOrMeta"] });
    await single.last().click({ modifiers: ["ControlOrMeta"] });
    await person(/^Mira Chen.*4 photos/).click();
    await button(page, "Merge people").click();
    await page
        .getByRole("dialog", { name: "Choose the profile to keep" })
        .getByRole("button", { name: profileName })
        .click();
    await button(page, "Merge").click();
    await expect(thumbnails(page)).toHaveCount(6);

    await button(page, "More options").click();
    await page.getByRole("menuitem", { name: "Review suggestions" }).click();
    await button(page, "Saved choices").click();
    const choices = page.getByRole("dialog", { name: "Saved choices" });
    await choices
        .getByRole("listitem")
        .filter({ hasText: /^3 / })
        .getByRole("button", { name: "No", exact: true })
        .click();
    await choices.getByRole("button", { name: "Save", exact: true }).click();
    await expect(thumbnails(page)).toHaveCount(3);
    expect((await readEdits()).slice(-2)).toEqual(
        expect.arrayContaining([
            { sourceId: similar, mergeInto: null },
            { sourceId: mira, notPerson: similar, rejected: true },
        ]),
    );

    // A stale worker record must never bring back hidden or trashed files.
    await thumbnails(page).first().click({ button: "right" });
    await page.getByRole("menuitem", { name: "Hide", exact: true }).click();
    await expect(thumbnails(page)).toHaveCount(2);
    await thumbnails(page).first().click({ button: "right" });
    await page.getByRole("menuitem", { name: "Delete", exact: true }).click();
    await button(page, "Move to trash").click();
    await expect(thumbnails(page)).toHaveCount(1);

    await button(page, "More options").click();
    await page.getByRole("menuitem", { name: "Reset" }).click();
    await button(page, "Reset").click();
    await button(page, "People").first().click();
    await expect(person(/Mira Chen/)).toHaveCount(0);
});
