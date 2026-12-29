import SwiftUI
import UIKit

// A paragraph whose words can be highlighted, with Talehold's own choices in the menu that comes up.
// SwiftUI's Text can't select part of itself, so this is a UIKit text view.
struct SelectableParagraph: UIViewRepresentable {
    let paragraph: ReaderParagraph
    let current: Int?
    let size: Double
    let serif: Bool
    let color: Color
    let highlight: Color
    let hereTitle: String                                  // "Audiobook is here", or "Play from here" for text that's already exact
    let tap: (ReaderSentence) -> Void
    let here: (ReaderSentence, Int, String) -> Void        // sentence, words into it, the highlighted text
    let bookmark: (ReaderSentence, Int, String) -> Void
    let selecting: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.delegate = context.coordinator
        let tapper = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tapper.delegate = context.coordinator
        view.addGestureRecognizer(tapper)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        // Redrawing would drop what's highlighted, so wait until the selection is gone.
        guard view.selectedRange.length == 0 else { return }
        let text = attributed()
        if view.attributedText != text { view.attributedText = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    private func attributed() -> NSAttributedString {
        var font = UIFont.systemFont(ofSize: size)
        if serif, let descriptor = font.fontDescriptor.withDesign(.serif) { font = UIFont(descriptor: descriptor, size: size) }
        let out = NSMutableAttributedString()
        for s in paragraph.sentences {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(color)]
            if s.id == current { attributes[.backgroundColor] = UIColor(highlight) }
            out.append(NSAttributedString(string: s.text, attributes: attributes))
            out.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        return out
    }

    // The sentence at a character, and how many words into it that is.
    func spot(at location: Int) -> (ReaderSentence, Int)? {
        var start = 0
        for s in paragraph.sentences {
            let text = s.text as NSString
            if location < start + text.length + 1 {
                let into = max(min(location - start, text.length), 0)
                return (s, HeardAlignment.tokens(text.substring(to: into)).count)
            }
            start += text.length + 1
        }
        return nil
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: SelectableParagraph
        init(_ parent: SelectableParagraph) { self.parent = parent }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView, view.selectedRange.length == 0,
                  let position = view.closestPosition(to: gesture.location(in: view)),
                  let spot = parent.spot(at: view.offset(from: view.beginningOfDocument, to: position)) else { return }
            parent.tap(spot.0)
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func textViewDidChangeSelection(_ view: UITextView) {
            if view.selectedRange.length > 0 { parent.selecting() }
        }

        func textView(_ view: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0, let spot = parent.spot(at: range.location) else { return UIMenu(children: suggestedActions) }
            let selected = (view.text as NSString).substring(with: range)
            let here = UIAction(title: parent.hereTitle, image: UIImage(systemName: "waveform")) { [weak self, weak view] _ in
                view?.selectedRange = NSRange(location: 0, length: 0)
                self?.parent.here(spot.0, spot.1, selected)
            }
            let mark = UIAction(title: "Bookmark", image: UIImage(systemName: "bookmark")) { [weak self, weak view] _ in
                view?.selectedRange = NSRange(location: 0, length: 0)
                self?.parent.bookmark(spot.0, spot.1, selected)
            }
            return UIMenu(children: [here, mark] + suggestedActions)
        }
    }
}
