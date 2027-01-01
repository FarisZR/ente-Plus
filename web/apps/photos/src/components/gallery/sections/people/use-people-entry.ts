import type { PeopleConsentDialog } from "@/components/gallery";
import { useModalVisibility } from "ente-base/components/utils/modal";
import { useMLStatusSnapshot } from "ente-new/photos/components/utils/use-snapshot";
import { isMLEnabled, isMLSupported } from "ente-new/photos/services/ml";
import { useCallback, useEffect, useRef, type ComponentProps } from "react";

export const usePeopleEntry = ({
    isCurrentDestination,
    isSynced,
    onUnavailable,
    onNavigate,
}: {
    isCurrentDestination: boolean;
    isSynced?: boolean;
    onUnavailable: () => void;
    onNavigate: () => void;
}) => {
    const mlStatus = useMLStatusSnapshot();
    const { show: showConsent, props: consentProps } = useModalVisibility();
    const pendingSearchReset = useRef<(() => void) | undefined>(undefined);
    useEffect(() => {
        if (
            isCurrentDestination &&
            !isSynced &&
            (!isMLSupported || mlStatus?.phase == "disabled")
        )
            onUnavailable();
    }, [isCurrentDestination, isSynced, mlStatus?.phase, onUnavailable]);
    const showPeople = useCallback(
        (resetSearch?: () => void) => {
            if (!isSynced && !isMLSupported) return false;
            if (!isSynced && !isMLEnabled()) {
                pendingSearchReset.current = resetSearch;
                showConsent();
                return false;
            }
            resetSearch?.();
            onNavigate();
            return true;
        },
        [showConsent, onNavigate, isSynced],
    );
    const dialogProps: ComponentProps<typeof PeopleConsentDialog> = {
        ...consentProps,
        onClose: () => {
            pendingSearchReset.current = undefined;
            consentProps.onClose();
        },
        onEnabled: () => {
            showPeople(pendingSearchReset.current);
        },
    };
    return { showPeople, dialogProps };
};
