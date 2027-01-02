import Foundation

/// A short multiple-choice check that the user really wrote down their new recovery phrase.
///
/// Each question asks for the word at a given position and offers a few choices: the correct
/// word plus distractors from the BIP39 English wordlist that do not appear anywhere in the
/// phrase (so no option is ambiguous). Multiple choice avoids typing recovery words on a
/// keyboard, which may learn or log input.
///
/// All values that hold recovery words have redacted descriptions and mirrors.
public struct BackupQuiz: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public struct Question: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        /// 1-based position of the word in the recovery phrase.
        public let position: Int
        /// Shuffled options, exactly one of which is correct.
        public let options: [String]
        private let correctWord: String

        public var id: Int { position }

        init(position: Int, options: [String], correctWord: String) {
            self.position = position
            self.options = options
            self.correctWord = correctWord
        }

        public func isCorrect(_ word: String) -> Bool {
            word == correctWord
        }

        public var description: String {
            "BackupQuiz.Question(position: \(position), options: <REDACTED>)"
        }

        public var debugDescription: String { description }

        public var customMirror: Mirror {
            Mirror(self, children: ["position": position, "options": "<REDACTED>"], displayStyle: .struct)
        }
    }

    public let questions: [Question]

    /// Builds a quiz using the system's cryptographically secure random number generator.
    public init(words: [String], questionCount: Int? = nil, optionsPerQuestion: Int = 4) {
        let resolvedCount = questionCount ?? (words.count >= 24 ? 6 : 4)
        var generator = SystemRandomNumberGenerator()
        self.init(words: words, questionCount: resolvedCount, optionsPerQuestion: optionsPerQuestion, using: &generator)
    }

    /// Builds a quiz with an injectable generator (for deterministic tests).
    public init<G: RandomNumberGenerator>(
        words: [String],
        questionCount: Int = 3,
        optionsPerQuestion: Int = 4,
        using generator: inout G
    ) {
        guard !words.isEmpty, questionCount > 0 else {
            self.questions = []
            return
        }

        let count = min(questionCount, words.count)
        let positions = Array(0..<words.count).shuffled(using: &generator).prefix(count).sorted()
        let phraseWords = Set(words)
        let distractorPool = BIP39Wordlist.english.filter { !phraseWords.contains($0) }
        let distractorCount = max(0, min(optionsPerQuestion - 1, distractorPool.count))

        self.questions = positions.map { index in
            let correct = words[index]
            var distractors: [String] = []
            distractors.reserveCapacity(distractorCount)
            var used = Set<String>()
            while distractors.count < distractorCount {
                guard let candidate = distractorPool.randomElement(using: &generator) else { break }
                if used.insert(candidate).inserted {
                    distractors.append(candidate)
                }
            }
            let options = ([correct] + distractors).shuffled(using: &generator)
            return Question(position: index + 1, options: options, correctWord: correct)
        }
    }

    /// `true` when every question has a selected answer and all answers are correct.
    public func isPassed(answers: [Int: String]) -> Bool {
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { question in
            guard let answer = answers[question.position] else { return false }
            return question.isCorrect(answer)
        }
    }

    public var description: String {
        "BackupQuiz(questionCount: \(questions.count), words: <REDACTED>)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["questionCount": questions.count, "words": "<REDACTED>"], displayStyle: .struct)
    }
}
