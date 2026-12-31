import { styled } from "@mui/material";
import { Overlay } from "ente-base/components/containers";
import log from "ente-base/log";
import { downloadManager } from "ente-gallery/services/download";
import type { EnteFile } from "ente-media/file";
import {
    LoadingThumbnail,
    StaticThumbnail,
} from "ente-new/photos/components/PlaceholderThumbnails";
import React, { useEffect, useState } from "react";
import { faceCrop } from "../services/ml";
import { UnstyledButton } from "./UnstyledButton";

interface ItemCardProps {
    TileComponent: React.FC<React.PropsWithChildren>;
    coverFile?: EnteFile | undefined;
    // This face must belong to coverFile.
    coverFaceID?: string | undefined;
    // A validated, locally decrypted crop from the synced people index.
    avatarURL?: string;
    // The downloader uses this to adjust thumbnail priority.
    isScrolling?: boolean;
    onClick?: () => void;
}

export const ItemCard: React.FC<React.PropsWithChildren<ItemCardProps>> = ({
    TileComponent,
    coverFile,
    coverFaceID,
    avatarURL,
    isScrolling,
    onClick,
    children,
}) => {
    const [loaded, setLoaded] = useState<{
        fileID: number;
        faceID?: string;
        url: string;
    }>();
    // A virtual row can be reused as soon as its previous cover is hidden.
    const coverImageURL =
        coverFile &&
        (avatarURL ??
            (loaded?.fileID === coverFile.id && loaded.faceID === coverFaceID
                ? loaded.url
                : undefined));

    useEffect(() => {
        if (!coverFile || avatarURL) return undefined;

        let didCancel = false;
        const onLoaded = (url: string | undefined) => {
            if (url && !didCancel)
                setLoaded({ fileID: coverFile.id, faceID: coverFaceID, url });
        };

        if (coverFaceID) {
            void faceCrop(coverFaceID, coverFile).then(onLoaded);
        } else {
            void downloadManager
                .renderableThumbnailURL(coverFile, isScrolling)
                .then(onLoaded)
                .catch((e: unknown) => {
                    log.warn("Failed to fetch thumbnail", e);
                });
        }

        return () => {
            didCancel = true;
        };
    }, [coverFile, coverFaceID, avatarURL, isScrolling]);

    return (
        <TileComponent {...{ onClick }}>
            {coverFile?.metadata.hasStaticThumbnail && !avatarURL ? (
                <StaticThumbnail fileType={coverFile.metadata.fileType} />
            ) : coverImageURL ? (
                <img src={coverImageURL} />
            ) : (
                <LoadingThumbnail />
            )}
            {children}
        </TileComponent>
    );
};

const BaseTile = styled("div")`
    display: flex;
    position: relative;
    border-radius: 4px;
    overflow: hidden;
    cursor: pointer;
    & > img {
        object-fit: cover;
        width: 100%;
        height: 100%;
        pointer-events: none;
    }
    user-select: none;
`;

export const PreviewItemTile = styled(BaseTile)`
    width: 48px;
    height: 48px;
`;

export const DuplicateItemTile = styled(BaseTile)`
    cursor: initial;
`;

export const BaseTileButton = styled(UnstyledButton)`
    color: inherit;
    text-align: inherit;

    display: flex;
    position: relative;
    border-radius: 4px;
    overflow: hidden;
    & > img {
        object-fit: cover;
        width: 100%;
        height: 100%;
        pointer-events: none;
    }
`;

export const TileBottomTextOverlay = styled(Overlay)`
    display: flex;
    justify-content: center;
    align-items: flex-end;
    padding: 6px;
    background: linear-gradient(transparent 30%, 80%, rgba(0 0 0 / 0.7));
    color: white;
`;

export const LargeFileTileOverlay = styled(Overlay)`
    display: flex;
    pointer-events: none;
`;
