import { MergeIcon } from "@hugeicons/core-free-icons";
import { HugeiconsIcon } from "@hugeicons/react";
import { IconButton, Tooltip } from "@mui/material";
import { useModalVisibility } from "ente-base/components/utils/modal";
import { useBaseContext } from "ente-base/context";
import { AssignPersonDialog } from "ente-new/photos/components/AssignPersonDialog";
import { usePeopleStateSnapshot } from "ente-new/photos/components/utils/use-snapshot";
import { mergePeople } from "ente-new/photos/services/immich";
import type { Person } from "ente-new/photos/services/ml/people";
import { t } from "i18next";
import { usePhotosNavigation } from "../../navigation/PhotosNavigationContext";

/** Makes one person out of the selected ones, which only the worker can do. */
export const MergePeople = ({
    selected,
    onComplete,
}: {
    selected: Person[];
    onComplete: () => void;
}) => {
    const { showMiniDialog } = useBaseContext();
    const { selectPerson } = usePhotosNavigation();
    const canMerge = usePeopleStateSnapshot()?.canMerge;
    const { show, props } = useModalVisibility();
    if (!canMerge || selected.length < 2) return null;

    const mergeInto = (target: string) => {
        props.onClose();
        showMiniDialog({
            title: t("merge_people"),
            message: t("merge_people_confirm"),
            continue: {
                text: t("merge"),
                color: "primary",
                action: async () => {
                    const id = await mergePeople(
                        target,
                        selected
                            .map(({ id }) => id)
                            .filter((id) => id != target),
                    );
                    onComplete();
                    selectPerson(id);
                },
            },
        });
    };
    return (
        <>
            <Tooltip title={t("merge_people")}>
                <IconButton aria-label={t("merge_people")} onClick={show}>
                    <HugeiconsIcon icon={MergeIcon} />
                </IconButton>
            </Tooltip>
            <AssignPersonDialog
                {...props}
                title={t("choose_person_to_keep")}
                people={selected}
                onSelectPerson={mergeInto}
            />
        </>
    );
};
