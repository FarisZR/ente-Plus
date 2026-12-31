import { useWrapAsyncOperation } from "@/components/utils/use-wrap-async";
import { HistoryIcon, MergeIcon } from "@hugeicons/core-free-icons";
import { HugeiconsIcon } from "@hugeicons/react";
import {
    Button,
    Dialog,
    DialogActions,
    DialogContent,
    DialogTitle,
    IconButton,
    List,
    ListItem,
    ListItemText,
    Tooltip,
} from "@mui/material";
import { useModalVisibility } from "ente-base/components/utils/modal";
import { ItemCard, PreviewItemTile } from "ente-new/photos/components/Tiles";
import type { ImmichCorrection } from "ente-new/photos/services/immich/people";
import { immichPeople } from "ente-new/photos/services/ml";
import type { Person } from "ente-new/photos/services/ml/people";
import { t } from "i18next";
import { useId } from "react";
import { useMergePeople } from "./use-immich-actions";

export const MergeSelectedPeople = ({
    selected,
    onComplete,
}: {
    selected: Person[];
    onComplete: () => void;
}) => {
    const { show, dialog } = useMergePeople(selected, selected, onComplete);
    return (
        <>
            <Tooltip title={t("merge_people")}>
                <IconButton aria-label={t("merge_people")} onClick={show}>
                    <HugeiconsIcon icon={MergeIcon} />
                </IconButton>
            </Tooltip>
            {dialog}
        </>
    );
};

export const PeopleCorrections = ({
    corrections,
}: {
    corrections: ImmichCorrection[];
}) => {
    const { show, props } = useModalVisibility();
    const titleID = useId();
    const undoChange = useWrapAsyncOperation(
        async (change: ImmichCorrection) => {
            await immichPeople().edit(change.undo);
        },
    );
    return (
        <>
            <Button
                variant="text"
                color="secondary"
                startIcon={<HugeiconsIcon icon={HistoryIcon} size={20} />}
                onClick={show}
            >
                {t("people_changes")}
            </Button>
            <Dialog
                {...props}
                aria-labelledby={titleID}
                maxWidth="xs"
                fullWidth
            >
                <DialogTitle id={titleID}>{t("people_changes")}</DialogTitle>
                <DialogContent>
                    <List disablePadding>
                        {props.open &&
                            corrections.map((change) => {
                                const { name, file, avatarURL, undo } = change;
                                const label =
                                    "mergeInto" in undo
                                        ? t("undo_merge")
                                        : "hidden" in undo
                                          ? t("show_person")
                                          : t("restore_match");
                                return (
                                    <ListItem
                                        key={JSON.stringify(undo)}
                                        disableGutters
                                        sx={{ gap: 1.5 }}
                                    >
                                        <ItemCard
                                            TileComponent={PreviewItemTile}
                                            coverFile={file}
                                            avatarURL={avatarURL}
                                        />
                                        <ListItemText
                                            sx={{ overflowWrap: "anywhere" }}
                                            primary={
                                                name ?? t("unnamed_person")
                                            }
                                            secondary={
                                                "fileID" in undo
                                                    ? file.metadata.title
                                                    : undefined
                                            }
                                        />
                                        <Button
                                            variant="text"
                                            size="small"
                                            onClick={() =>
                                                void undoChange(change)
                                            }
                                        >
                                            {label}
                                        </Button>
                                    </ListItem>
                                );
                            })}
                    </List>
                </DialogContent>
                <DialogActions>
                    <Button variant="text" onClick={props.onClose}>
                        {t("close")}
                    </Button>
                </DialogActions>
            </Dialog>
        </>
    );
};
