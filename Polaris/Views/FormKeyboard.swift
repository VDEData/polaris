import SwiftUI
import UIKit

extension View {
    /// Brings the whole row `id` above the keyboard, with a little room under it, while
    /// `focused`. In a sheet the system scrolls only far enough to show the field's line of text,
    /// so the row's lower edge stayed behind the keyboard (folded, and open tall). It runs
    /// whenever the keyboard settles, so unfolding or turning the phone with it up does the same.
    /// Put it on the form, and `.id(id)` on the field.
    func keepsRowAboveKeyboard<ID: Hashable>(_ id: ID, while focused: Bool) -> some View {
        modifier(RowAboveKeyboard(id: id, focused: focused))
    }
}

private struct RowAboveKeyboard<ID: Hashable>: ViewModifier {
    var id: ID
    var focused: Bool
    /// Between the row and the keyboard: enough to see the row's corners end.
    private let room: CGFloat = 16

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                // Moves the bottom the scroll lines the row up with, not just the content's end.
                .safeAreaPadding(.bottom, focused ? room : 0)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
                    guard focused else { return }
                    withAnimation { proxy.scrollTo(id, anchor: .bottom) }
                }
        }
    }
}
