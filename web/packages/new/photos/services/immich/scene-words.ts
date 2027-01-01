// A text as the numbers which the search model reads. This has to do the same
// as `rust/crates/ml/src/clip/scene_text.rs`, where the tests explain more.

export const tokenCount = 64;
const end = 1;

/** The model's pieces of text, each with its number. */
export class SceneWords {
    private numbers = new Map<string, number>();
    /** For characters which are not a piece of their own. */
    private bytes: number[];

    constructor(text: string) {
        const lines = text.replace(/\n$/, "").split("\n");
        for (const [number, line] of lines.entries())
            this.numbers.set(
                line.replace(/\\(.)/g, (_, c: string) => (c == "n" ? "\n" : c)),
                number,
            );
        this.bytes = Array.from({ length: 256 }, (_, byte) => {
            const hex = byte.toString(16).toUpperCase().padStart(2, "0");
            const key = `<0x${hex}>`;
            // A tab is only there as a piece of its own.
            const number =
                this.numbers.get(key) ??
                (byte < 128
                    ? this.numbers.get(String.fromCharCode(byte))
                    : undefined);
            if (number === undefined) throw new Error("Invalid scene words");
            this.numbers.delete(key);
            return number;
        });
    }

    tokenize(text: string) {
        const ids = this.merge(normalize(text)).slice(0, tokenCount - 1);
        return Int32Array.from({ length: tokenCount }, (_, i) =>
            i == ids.length ? end : (ids[i] ?? 0),
        );
    }

    /** Joins neighbors which are a piece together, lowest number first. */
    merge(text: string) {
        const pieces = Array.from(text);
        // A character made of bytes never merges.
        const isKnown = pieces.map((piece) => this.numbers.has(piece));
        while (true) {
            let best: { at: number; number: number } | undefined;
            for (let at = 0; at + 1 < pieces.length; at++) {
                if (!isKnown[at] || !isKnown[at + 1]) continue;
                const number = this.numbers.get(pieces[at]! + pieces[at + 1]!);
                if (number !== undefined && number < (best?.number ?? Infinity))
                    best = { at, number };
            }
            if (!best) break;
            pieces.splice(best.at, 2, pieces[best.at]! + pieces[best.at + 1]!);
            isKnown.splice(best.at, 1);
        }
        return pieces.flatMap(
            (piece) =>
                this.numbers.get(piece) ??
                [...new TextEncoder().encode(piece)].map(
                    (byte) => this.bytes[byte]!,
                ),
        );
    }
}

/** Like the texts which the model was trained with. */
const normalize = (text: string) =>
    text
        .replaceAll("_", " ")
        .replace(/[!-/:-@[-`{-~]/g, "")
        .split(/\s+/u)
        .filter((word) => word)
        .map((word) => word.toLowerCase())
        .join("▁");
