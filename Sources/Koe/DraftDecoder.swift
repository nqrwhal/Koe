/// Greedy lookup decoding shared by the speech recognizer and the text model.
/// The draft only proposes tokens. Each one must be predicted by the target
/// model, including punctuation. A failed or unfinished decode is never pasted.
enum DraftDecoder {
    static func decode(
        source: [Int],
        stop: Set<Int>,
        limit: Int,
        window: Int = 16,
        prefill: ([Int]) -> [Int],
        predict: ([Int]) -> [Int],
        rewind: (Int) -> Bool
    ) -> [Int]? {
        var output: [Int] = []
        var position = 0
        guard !Task.isCancelled, limit > 0 else { return nil }
        // Append the initial draft to the causal prompt. Its last prompt
        // token predicts draft[0] without seeing it. Each subsequent token
        // predicts the next one, exactly as in the continuation loop.
        var draft = Array(source.prefix(min(limit, window)))
        var predictions = prefill(draft)
        while !Task.isCancelled {
            guard predictions.count == draft.count + 1 else { return nil }
            var accepted = 0
            while accepted < draft.count && draft[accepted] == predictions[accepted]
                && !stop.contains(predictions[accepted]) {
                accepted += 1
            }
            if accepted < draft.count && !rewind(draft.count - accepted) { return nil }
            if output.isEmpty { position = accepted }
            output += draft.prefix(accepted)
            let next = predictions[accepted]
            if output.count >= 24 && Set(output.suffix(24)).count <= 3 { return nil }
            if stop.contains(next) { return output }
            guard output.count < limit else { return nil }
            output.append(next)
            draft = continuation(of: output, in: source, from: &position,
                                 limit: min(window, limit - output.count))
            predictions = predict([next] + draft)
        }
        return nil
    }

    private static func continuation(
        of output: [Int], in source: [Int], from position: inout Int, limit: Int
    ) -> [Int] {
        guard position < source.count, limit > 0 else { return [] }
        for n in stride(from: min(3, output.count), through: 1, by: -1) {
            let suffix = output.suffix(n)
            for i in position..<source.count where i + n <= source.count {
                if source[i..<(i + n)].elementsEqual(suffix) {
                    position = i + 1
                    return Array(source[(i + n)...].prefix(limit))
                }
            }
        }
        return []
    }
}
