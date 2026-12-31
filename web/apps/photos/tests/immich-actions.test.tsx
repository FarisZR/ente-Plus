import type { EnteFile } from "ente-media/file";
import type { Person } from "ente-new/photos/services/ml/people";
import { renderToStaticMarkup } from "react-dom/server";
import { beforeEach, expect, test, vi } from "vitest";
import {
    useImmichActions,
    useMergePeople,
} from "../src/components/gallery/sections/people/use-immich-actions";

const { edit, confirm, selectPerson, pickTarget, input } = vi.hoisted(() => ({
    edit: vi.fn(() => Promise.resolve()),
    confirm:
        vi.fn<(props: { continue: { action: () => Promise<void> } }) => void>(),
    selectPerson: vi.fn(),
    pickTarget:
        vi.fn<
            (props: {
                people: Person[];
                onSelectPerson: (id: string) => void;
            }) => void
        >(),
    input: vi.fn<
        (props: {
            onSubmit: (
                name: string,
                setError: (message: string) => void,
            ) => Promise<void>;
        }) => void
    >(),
}));

vi.mock("ente-base/components/utils/modal", () => ({
    useModalVisibility: () => ({
        show: vi.fn(),
        props: { open: true, onClose: vi.fn() },
    }),
}));
vi.mock("ente-base/context", () => ({
    useBaseContext: () => ({ showMiniDialog: confirm }),
}));
vi.mock("../src/components/gallery/navigation/PhotosNavigationContext", () => ({
    usePhotosNavigation: () => ({ selectPerson }),
}));
vi.mock("@/components/utils/use-wrap-async", () => ({
    useWrapAsyncOperation: (fn: unknown) => fn,
}));
vi.mock("ente-new/photos/services/ml", () => ({
    immichPeople: () => ({ edit }),
}));
vi.mock("ente-new/photos/components/AssignPersonDialog", () => ({
    AssignPersonDialog: (props: Parameters<typeof pickTarget>[0]) => {
        pickTarget(props);
        return null;
    },
}));
vi.mock("ente-base/components/SingleInputDialog", () => ({
    SingleInputDialog: (props: Parameters<typeof input>[0]) => {
        input(props);
        return null;
    },
}));
vi.mock("i18next", () => ({ t: (key: string) => key }));

const people: Person[] = ["a", "b", "c"].map((id) => ({
    type: "immich",
    id,
    name: id === "b" ? "Blair" : undefined,
    fileIDs: [1],
    isPinned: false,
    hideFromMemories: false,
    displayFaceID: undefined,
    displayFaceFile: { id: 1 } as EnteFile,
}));

beforeEach(() => vi.clearAllMocks());

const controls = (person: Person) => {
    let result: ReturnType<typeof useImmichActions>;
    const Harness = () => {
        result = useImmichActions(person, people);
        return result.dialogs;
    };
    renderToStaticMarkup(<Harness />);
    return result!.actions;
};

test("a profile can be named, hidden and merged with another unnamed profile", async () => {
    const actions = controls(people[0]!);
    const setError = vi.fn();
    const { onSubmit } = input.mock.calls[0]![0];
    await onSubmit("  ", setError);
    expect(setError).toHaveBeenCalledWith("required");
    expect(edit).not.toHaveBeenCalled();
    await onSubmit("  Alex  ", setError);
    expect(edit).toHaveBeenCalledWith({ sourceId: "a", name: "Alex" });
    actions.find(({ label }) => label === "ignore")!.onClick();
    expect(edit).toHaveBeenCalledOnce();
    await confirm.mock.calls[0]![0].continue.action();
    expect(edit).toHaveBeenCalledWith({ sourceId: "a", hidden: true });
    const picker = pickTarget.mock.calls[0]![0];
    expect(picker.people.map(({ id }) => id)).toEqual(["b", "c"]);
    picker.onSelectPerson("c");
    await confirm.mock.calls[1]![0].continue.action();
    expect(edit).toHaveBeenCalledWith({ sourceId: "a", mergeInto: "c" });
    expect(selectPerson).toHaveBeenCalledWith("c");
});

test("clearing a name persists an explicit empty override", () => {
    controls(people[1]!)
        .find(({ label }) => label === "clear_person_name")!
        .onClick();
    expect(edit).toHaveBeenCalledWith({ sourceId: "b", name: "" });
});

test("a bulk merge preserves its selected target, waits for confirmation and clears the selection", async () => {
    const clearSelection = vi.fn();
    const Harness = () => useMergePeople(people, people, clearSelection).dialog;
    renderToStaticMarkup(<Harness />);
    pickTarget.mock.calls[0]![0].onSelectPerson("b");
    expect(edit).not.toHaveBeenCalled();
    await confirm.mock.calls[0]![0].continue.action();
    expect(edit).toHaveBeenCalledWith(
        { sourceId: "a", mergeInto: "b" },
        { sourceId: "c", mergeInto: "b" },
    );
    expect(clearSelection).toHaveBeenCalledOnce();
    expect(selectPerson).toHaveBeenCalledWith("b");
});
