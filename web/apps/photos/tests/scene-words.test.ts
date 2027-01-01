import {
    SceneWords,
    tokenCount,
} from "ente-new/photos/services/immich/scene-words";
import { expect, test } from "vitest";

// The same cases as in `rust/crates/ml/src/clip/scene_text.rs`.

const words = (...pieces: string[]) => {
    const bytes = Array.from({ length: 256 }, (_, byte) =>
        byte == 9
            ? "\t"
            : `<0x${byte.toString(16).toUpperCase().padStart(2, "0")}>`,
    );
    return new SceneWords(
        ["<pad>", "<eos>", ...bytes, ...pieces].join("\n") + "\n",
    );
};

const pieces = (words: SceneWords, query: string) => {
    const ids = [...words.tokenize(query)];
    expect(ids).toHaveLength(tokenCount);
    const end = ids.indexOf(1);
    expect(ids.slice(end + 1).every((id) => id == 0)).toBe(true);
    return ids.slice(0, end).map((id) => id - 258);
};

test("merges the lowest number first", () => {
    const some = words("bc", "ab", "abc", "a", "b", "c", "▁", "▁a");
    expect(pieces(some, "abc")).toEqual([2]);
    expect(pieces(some, "ab")).toEqual([1]);
    expect(pieces(some, "abab c")).toEqual([1, 1, 6, 5]);
    expect(pieces(some, "aab")).toEqual([3, 1]);
    expect(pieces(some, "b a")).toEqual([4, 7]);
    expect(pieces(some, "")).toEqual([]);
});

test("cleans the query and spells unknown characters", () => {
    const some = words("c", "a", "t", "ca", "▁");
    expect(pieces(some, "  Ca_T?! ")).toEqual([3, 4, 2]);
    expect(some.merge("é")).toEqual([2 + 0xc3, 2 + 0xa9]);
    const ids = some.tokenize("cat ".repeat(100));
    expect([ids.length, ids[tokenCount - 1]]).toEqual([tokenCount, 1]);
    expect(() => new SceneWords("<pad>\n")).toThrow();
});
