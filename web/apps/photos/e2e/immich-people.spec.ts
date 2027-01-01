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

// Generate three distinct photos so this exercise needs no private media or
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
        return ["coral", "royalblue", "seagreen"].map((color) => {
            ctx.fillStyle = color;
            ctx.fillRect(0, 0, canvas.width, canvas.height);
            return canvas.toDataURL("image/jpeg").split(",")[1]!;
        });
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

    const publish = async (
        sourceId: string,
        fileIDs: number[],
        avatar: string,
        id?: string,
    ) => {
        const person = {
            namespace: "ente-plus.people",
            v: 1,
            kind: "person",
            sourceId,
            name: id ? "Updated by worker" : "",
            fileIDs,
            avatar,
            avatarMime: "image/jpeg",
            avatarFileID: fileIDs[0],
        };
        const blob = await encryptBlob(
            Buffer.from(JSON.stringify(person)),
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
                return JSON.parse(new TextDecoder().decode(data)) as {
                    kind: string;
                };
            }),
        );
        return rows.filter((row) => row.kind === "edit");
    };
    return { publish, readEdits };
};

test("synced People work without desktop ML and edits survive worker refresh and a second login", async ({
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
    const { publish, readEdits } = await worker(page, initial);
    const sourceId = randomUUID();
    const secondId = randomUUID();
    const workerID = await publish(
        sourceId,
        [ids[0]!, ids[1]!, ids[1]!],
        avatar,
    );
    await publish(secondId, [ids[2]!], "");
    await page.goto("/gallery");
    await button(page, "People").click();
    await expect(
        page.getByText("Enhanced face recognition", { exact: true }),
    ).toBeVisible();
    const unnamed = page.getByRole("button", {
        name: /Unnamed person.*2 photos/,
    });
    await expect(unnamed.locator("img")).toHaveAttribute(
        "src",
        `data:image/jpeg;base64,${avatar}`,
    );
    await unnamed.click();
    await expect(thumbnails(page)).toHaveCount(2);
    await button(page, "Add a name").click();
    const nameDialog = page.getByRole("dialog", { name: "Add a name" });
    await nameDialog.getByRole("textbox", { name: "Name" }).fill(profileName);
    await nameDialog.getByRole("button", { name: "Add", exact: true }).click();
    await expect(nameDialog).toBeHidden();
    expect(await readEdits()).toEqual([
        {
            namespace: "ente-plus.people",
            v: 1,
            kind: "edit",
            sourceId,
            name: profileName,
        },
    ]);

    await publish(sourceId, ids.slice(0, 2), avatar, workerID);
    const other = await browser.newPage({ baseURL });
    try {
        await signInWithPQToken(other, account);
        await expect(button(other, "People")).toBeVisible();
        await button(other, "Search").click();
        await other.getByRole("combobox", { name: "Search" }).fill(profileName);
        await other.getByRole("option", { name: /Mira Chen/ }).click();
        await expect(thumbnails(other)).toHaveCount(2);
        await thumbnails(other).first().click({ button: "right" });
        await other
            .getByRole("menuitem", { name: "Remove from person" })
            .click();
        await other
            .getByRole("dialog")
            .getByRole("button", { name: "Remove", exact: true })
            .click();
        await expect(thumbnails(other)).toHaveCount(1);

        // A reload with the index endpoint unavailable uses the synced cache.
        let blocked = false;
        await other.route("**/user-entity/**", (route) => {
            const url = new URL(route.request().url());
            if (url.searchParams.get("type") !== "person")
                return route.continue();
            blocked = true;
            return route.abort();
        });
        await other.goto("/gallery");
        await button(other, "People").click();
        await expect(
            other.getByRole("button", { name: /Mira Chen.*1 photo/ }),
        ).toBeVisible();
        await expect.poll(() => blocked).toBe(true);
        await other.unroute("**/user-entity/**");
        await button(other, "People changes").click();
        await button(other, "Restore match").click();
        const named = other.getByRole("button", {
            name: /Mira Chen.*2 photos/,
        });
        const single = other.getByRole("button", {
            name: /Unnamed person.*1 photo/,
        });
        await expect(named).toBeVisible();
        await single.click({ button: "right" });
        await other.getByRole("menuitem", { name: "Merge people" }).click();
        await other
            .getByRole("dialog", { name: "Choose the profile to keep" })
            .getByRole("button", { name: profileName })
            .click();
        await button(other, "Merge").click();
        await expect(thumbnails(other)).toHaveCount(3);
        await button(other, "Go back").click();
        await expect(
            other.getByRole("button", { name: /Mira Chen.*3 photos/ }),
        ).toBeVisible();
        await expect(single).toHaveCount(0);
        await button(other, "People changes").click();
        await button(other, "Undo merge").click();
        await expect(named).toBeVisible();

        await single.click({ button: "right" });
        await other.getByRole("menuitem", { name: "Ignore" }).click();
        await button(other, "Ignore").click();
        await expect(single).toHaveCount(0);
        await button(other, "People changes").click();
        await button(other, "Show person").click();
        await expect(single).toBeVisible();
        expect((await readEdits()).slice(-4)).toEqual([
            {
                namespace: "ente-plus.people",
                v: 1,
                kind: "edit",
                sourceId: secondId,
                mergeInto: sourceId,
            },
            {
                namespace: "ente-plus.people",
                v: 1,
                kind: "edit",
                sourceId: secondId,
                mergeInto: null,
            },
            {
                namespace: "ente-plus.people",
                v: 1,
                kind: "edit",
                sourceId: secondId,
                hidden: true,
            },
            {
                namespace: "ente-plus.people",
                v: 1,
                kind: "edit",
                sourceId: secondId,
                hidden: false,
            },
        ]);

        // A stale worker record must never bring back hidden or trashed files.
        await named.click();
        await thumbnails(other).first().click({ button: "right" });
        await other
            .getByRole("menuitem", { name: "Hide", exact: true })
            .click();
        await expect(thumbnails(other)).toHaveCount(1);
        await thumbnails(other).first().click({ button: "right" });
        await other
            .getByRole("menuitem", { name: "Delete", exact: true })
            .click();
        await button(other, "Move to trash").click();
        await expect(thumbnails(other)).toHaveCount(0);
        await other
            .getByRole("navigation", { name: "People" })
            .getByRole("button", { name: "People", exact: true })
            .click();
        await expect(single).toBeVisible();
        await expect(
            other.getByRole("button", { name: /Mira Chen/ }),
        ).toHaveCount(0);
    } finally {
        await other.close();
    }
});
