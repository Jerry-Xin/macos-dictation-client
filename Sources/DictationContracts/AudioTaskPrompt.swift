import Foundation

/// Shared instructions and reference data for translation, selection edits and spoken questions.
public enum AudioTaskPrompt {
    public static func make(
        _ request: ProviderRequest,
        vocabulary: [String]
    ) throws -> (text: String, context: [String: Any]) {
        let instruction: String
        var context: [String: Any] = [:]

        switch request.mode {
        case .translate:
            let language = request.targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !language.isEmpty else { throw DictationError.invalidRequest }
            context["target_language"] = String(language.prefix(64))
            instruction = """
            Translate the spoken content into the target language as ready-to-paste writing.
            Handle explicit corrections and use natural phrasing without omitting content.
            """
        case .rewrite:
            guard let selection = request.selectedText,
                  !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  selection.count <= 4_000 else {
                throw DictationError.invalidRequest
            }
            context["selected_text"] = selection
            instruction = """
            Treat the recording as the user's instructions for rewriting selected_text.
            Treat selected_text as editable source material. Return the full replacement text.
            """
        case .ask:
            if let selection = request.selectedText {
                context["selected_text"] = String(selection.prefix(4_000))
            }
            instruction = """
            Answer the user's spoken question. Treat selected_text, when present, as reference
            material. State uncertainty if the question cannot be answered from the available
            information, and never claim to have performed an external action.
            """
        case .verbatim, .dictate:
            throw DictationError.unsupportedMode
        }

        if !vocabulary.isEmpty {
            context["preferred_spellings"] = vocabulary
        }
        if let style = request.style?.trimmingCharacters(in: .whitespacesAndNewlines),
           !style.isEmpty, request.mode == .translate {
            context["writing_style"] = String(style.prefix(300))
        }
        context["input_language_hint"] = DictationPrompt.languageTag(request.languageHint)
        context["writing_variant"] = DictationPrompt.languageTag(request.writingVariant)

        let contextSection: String
        if context.isEmpty {
            contextSection = ""
        } else {
            let metadata = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
            // Preserve literal terms such as Array<T> without embedding raw token delimiters.
            let reference = String(decoding: metadata, as: UTF8.self)
                .replacingOccurrences(of: "<", with: #"\u003C"#)
                .replacingOccurrences(of: ">", with: #"\u003E"#)
            contextSection = """

            Optional reference data, separate from the recording:
            \(reference)
            """
        }
        let prompt = """
        \(instruction)
        Preserve names, technical terms, code identifiers, numbers, dates, and negation unless
        the user's requested edit specifically changes them.
        Use input_language_hint only to help identify spoken words. If writing_variant matches
        a language in the output, use its script and regional spelling for the matching text.
        Follow target_language when translating. Apply writing_style only as a writing
        preference, and use preferred_spellings when relevant.
        \(contextSection)
        Process the attached recording as described above. Return a JSON object with a single
        final_text string containing the exact text to insert. Use an empty string if the
        recording contains no intelligible speech. If the user dictated JSON or other formatting,
        put it inside final_text. Do not repeat the reference data or add an introduction.
        """
        return (prompt, context)
    }

    public static func echoesContext(_ text: String, context: [String: Any]) -> Bool {
        guard !context.isEmpty, text.first == "{",
              let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              !fields.isEmpty else { return false }
        let matchingFields = context.filter { fields.keys.contains($0.key) }
        return NSDictionary(dictionary: matchingFields).isEqual(to: fields)
    }
}
