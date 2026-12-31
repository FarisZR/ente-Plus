import { useWrapAsyncOperation } from "@/components/utils/use-wrap-async";
import {
    Add01Icon,
    Cancel01Icon,
    Edit02Icon,
    MergeIcon,
    UserBlock01Icon,
} from "@hugeicons/core-free-icons";
import type { IconSvgElement } from "@hugeicons/react";
import { SingleInputDialog } from "ente-base/components/SingleInputDialog";
import { useModalVisibility } from "ente-base/components/utils/modal";
import { useBaseContext } from "ente-base/context";
import { AssignPersonDialog } from "ente-new/photos/components/AssignPersonDialog";
import { immichPeople } from "ente-new/photos/services/ml";
import type { Person } from "ente-new/photos/services/ml/people";
import { t } from "i18next";
import { useMemo } from "react";
import { usePhotosNavigation } from "../../navigation/PhotosNavigationContext";

export const useMergePeople = (
    sources: Person[],
    targets: Person[],
    onComplete?: () => void,
) => {
    const { showMiniDialog } = useBaseContext();
    const { selectPerson } = usePhotosNavigation();
    const { show, props } = useModalVisibility();
    const mergeInto = (target: string) => {
        const changes = sources
            .filter((p) => p.type === "immich" && p.id !== target)
            .map(({ id }) => ({ sourceId: id, mergeInto: target }));
        props.onClose();
        showMiniDialog({
            title: t("merge_people"),
            message: t("merge_people_confirm"),
            continue: {
                text: t("merge"),
                color: "primary",
                action: async () => {
                    await immichPeople().edit(...changes);
                    onComplete?.();
                    selectPerson(target);
                },
            },
        });
    };
    return {
        show,
        dialog: props.open && (
            <AssignPersonDialog
                {...props}
                title={t("choose_person_to_keep")}
                people={targets}
                onSelectPerson={mergeInto}
            />
        ),
    };
};

export const useImmichActions = (
    person: Person | undefined,
    people: Person[],
) => {
    const { showMiniDialog } = useBaseContext();
    const { show: showName, props } = useModalVisibility();
    const targets = useMemo(
        () =>
            person?.type === "immich"
                ? people.filter(
                      (p) => p.type === "immich" && p.id !== person.id,
                  )
                : [],
        [person, people],
    );
    const merge = useMergePeople(person ? [person] : [], targets);
    const clearName = useWrapAsyncOperation(async () => {
        if (person?.type === "immich")
            await immichPeople().edit({ sourceId: person.id, name: "" });
    });
    const actions: {
        label: string;
        icon: IconSvgElement;
        onClick: () => void;
    }[] = [];
    if (person?.type !== "immich") return { actions, showName, dialogs: null };

    const { id: sourceId, name } = person;
    actions.push({
        label: name ? t("rename") : t("add_a_name"),
        icon: name ? Edit02Icon : Add01Icon,
        onClick: showName,
    });
    if (targets.length)
        actions.push({
            label: t("merge_people"),
            icon: MergeIcon,
            onClick: merge.show,
        });
    if (name)
        actions.push({
            label: t("clear_person_name"),
            icon: Cancel01Icon,
            onClick: () => void clearName(),
        });
    actions.push({
        label: t("ignore"),
        icon: UserBlock01Icon,
        onClick: () =>
            showMiniDialog({
                title: t("ignore_person_confirm"),
                message: t("ignore_person_confirm_message"),
                continue: {
                    text: t("ignore"),
                    color: "primary",
                    action: () =>
                        immichPeople().edit({ sourceId, hidden: true }),
                },
            }),
    });

    return {
        actions,
        showName,
        dialogs: (
            <>
                <SingleInputDialog
                    {...props}
                    title={name ? t("rename_person") : t("add_a_name")}
                    label={t("name")}
                    placeholder={t("enter_name")}
                    autoComplete="name"
                    initialValue={name}
                    submitButtonTitle={name ? t("rename") : t("add")}
                    onSubmit={async (value, setError) => {
                        if (!value.trim()) {
                            setError(t("required"));
                            return;
                        }
                        await immichPeople().edit({
                            sourceId,
                            name: value.trim(),
                        });
                    }}
                />
                {merge.dialog}
            </>
        ),
    };
};
