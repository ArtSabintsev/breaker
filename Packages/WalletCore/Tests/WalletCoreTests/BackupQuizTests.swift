import XCTest
@testable import WalletCore

final class BackupQuizTests: XCTestCase {
    // Public BIP39 test vector only — never use for real funds.
    private let publicTestVector = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        .split(separator: " ").map(String.init)

    /// Deterministic SplitMix64 generator so quiz construction is reproducible in tests.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func testQuestionsHaveDistinctSortedPositionsAndOneCorrectOption() {
        for seed in UInt64(1)...25 {
            var generator = SeededGenerator(state: seed)
            let quiz = BackupQuiz(words: publicTestVector, questionCount: 3, optionsPerQuestion: 4, using: &generator)
            XCTAssertEqual(quiz.questions.count, 3)

            let positions = quiz.questions.map(\.position)
            XCTAssertEqual(positions, positions.sorted())
            XCTAssertEqual(Set(positions).count, 3)

            for question in quiz.questions {
                XCTAssertTrue((1...publicTestVector.count).contains(question.position))
                XCTAssertEqual(question.options.count, 4)
                XCTAssertEqual(Set(question.options).count, 4, "Options must be distinct")
                let correctOptions = question.options.filter { question.isCorrect($0) }
                XCTAssertEqual(correctOptions, [publicTestVector[question.position - 1]])
                // Distractors never come from the phrase itself, so no option is ambiguous.
                let distractors = question.options.filter { !question.isCorrect($0) }
                XCTAssertTrue(distractors.allSatisfy { !publicTestVector.contains($0) })
            }
        }
    }

    func testIsPassedRequiresAllCorrectAnswers() {
        var generator = SeededGenerator(state: 42)
        let quiz = BackupQuiz(words: publicTestVector, using: &generator)
        var answers: [Int: String] = [:]
        XCTAssertFalse(quiz.isPassed(answers: answers))

        for question in quiz.questions {
            answers[question.position] = publicTestVector[question.position - 1]
        }
        XCTAssertTrue(quiz.isPassed(answers: answers))

        let first = quiz.questions[0]
        answers[first.position] = first.options.first { !first.isCorrect($0) }
        XCTAssertFalse(quiz.isPassed(answers: answers))
    }

    func testQuizNeverExposesWordsInDescriptionsOrDump() {
        let quiz = BackupQuiz(words: publicTestVector)
        XCTAssertEqual(quiz.questions.count, 4)
        var dumped = ""
        dump(quiz, to: &dumped)
        for rendered in [String(describing: quiz), String(reflecting: quiz), dumped] {
            XCTAssertFalse(rendered.contains("abandon"))
            XCTAssertFalse(rendered.contains("about"))
        }
        for question in quiz.questions {
            var dumpedQuestion = ""
            dump(question, to: &dumpedQuestion)
            for word in publicTestVector {
                XCTAssertFalse(String(describing: question).contains(word))
                XCTAssertFalse(dumpedQuestion.contains(word))
            }
        }
    }

    func testEmptyPhraseProducesNoQuestionsAndNeverPasses() {
        let quiz = BackupQuiz(words: [])
        XCTAssertTrue(quiz.questions.isEmpty)
        XCTAssertFalse(quiz.isPassed(answers: [:]))
    }
}
