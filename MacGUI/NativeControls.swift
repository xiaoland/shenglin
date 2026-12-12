import AppKit
import SwiftUI

/// SwiftUI owns the value. AppKit owns focus, keyboard tracking and the accessibility node.
@MainActor final class ControlAction: NSObject {
    var perform: (NSControl) -> Void = { _ in }
    @objc func invoke(_ sender: NSControl) { perform(sender) }
    func connect<T: NSControl>(_ control: T) -> T {
        control.target = self
        control.action = #selector(invoke(_:))
        return control
    }
}

struct NativeSwitch: NSViewRepresentable {
    let title: String
    @Binding var value: Bool
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _value = isOn
    }

    func makeCoordinator() -> ControlAction { ControlAction() }
    func makeNSView(context: Context) -> NSSwitch { context.coordinator.connect(NSSwitch()) }
    func updateNSView(_ control: NSSwitch, context: Context) {
        context.coordinator.perform = { sender in value = (sender as? NSSwitch)?.state == .on }
        control.setAccessibilityLabel(title)
        control.state = value ? .on : .off
        control.isEnabled = enabled
    }
}

struct SwitchRow: View {
    let title: String
    let detail: String?
    @Binding var value: Bool
    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _value = isOn
    }
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 6)
            NativeSwitch(title, isOn: $value).fixedSize()
        }
        .frame(minHeight: 22)
    }
}

struct NativeButton: NSViewRepresentable {
    let title: String
    let symbol: String?
    let flat: Bool
    let destructive: Bool
    let key: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, symbol: String? = nil, flat: Bool = false,
         destructive: Bool = false, key: String = "", action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.flat = flat
        self.destructive = destructive
        self.key = key
        self.action = action
    }
    func makeCoordinator() -> ControlAction { ControlAction() }
    func makeNSView(context: Context) -> NSButton {
        let button = context.coordinator.connect(NSButton(title: title, target: nil, action: nil))
        button.bezelStyle = flat ? .recessed : .rounded
        button.isBordered = !flat
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }
    func updateNSView(_ control: NSButton, context: Context) {
        context.coordinator.perform = { _ in action() }
        control.title = title
        control.keyEquivalent = key
        control.keyEquivalentModifierMask = []
        control.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        control.imagePosition = symbol == nil ? .noImage : .imageLeading
        control.contentTintColor = destructive ? .systemRed : nil
        control.isEnabled = enabled
        control.setAccessibilityLabel(title)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

struct NativePicker<Value: Hashable>: NSViewRepresentable {
    let label: String
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    @Environment(\.isEnabled) private var enabled
    func makeCoordinator() -> ControlAction { ControlAction() }
    func makeNSView(context: Context) -> NSPopUpButton {
        context.coordinator.connect(NSPopUpButton(frame: .zero, pullsDown: false))
    }
    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.perform = { sender in
            guard let i = (sender as? NSPopUpButton)?.indexOfSelectedItem, options.indices.contains(i) else { return }
            selection = options[i]
        }
        let names = options.map(title)
        if button.itemTitles != names {
            button.removeAllItems()
            for name in names { button.menu?.addItem(withTitle: name, action: nil, keyEquivalent: "") }
        }
        button.setAccessibilityLabel(label)
        button.selectItem(at: options.firstIndex(of: selection) ?? -1)
        button.isEnabled = enabled
    }
}

final class TrackingSlider: NSSlider {
    var editing: (Bool) -> Void = { _ in }
    private(set) var dragging = false
    override func mouseDown(with event: NSEvent) {
        dragging = true
        editing(true)
        super.mouseDown(with: event)
        dragging = false
        editing(false)
    }
}

struct NativeSlider: NSViewRepresentable {
    let title: String
    @Binding var value: Double
    let maximum: Double
    let editing: (Bool) -> Void
    @Environment(\.isEnabled) private var enabled
    func makeCoordinator() -> ControlAction { ControlAction() }
    func makeNSView(context: Context) -> TrackingSlider {
        let slider = context.coordinator.connect(TrackingSlider())
        slider.isContinuous = true
        slider.minValue = 0
        slider.maxValue = maximum
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }
    func updateNSView(_ slider: TrackingSlider, context: Context) {
        context.coordinator.perform = { sender in
            guard let slider = sender as? TrackingSlider else { return }
            value = (slider.doubleValue * 20).rounded() / 20
            if !slider.dragging { editing(false) }
        }
        slider.setAccessibilityLabel(title)
        slider.editing = editing
        if !slider.dragging { slider.doubleValue = value }
        slider.isEnabled = enabled
    }
}


struct NativeField: NSViewRepresentable {
    let label: String
    @Binding var text: String
    var prompt: String?
    @Environment(\.isEnabled) private var enabled

    final class Delegate: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSTextField { text.wrappedValue = field.stringValue }
        }
    }
    func makeCoordinator() -> Delegate { Delegate($text) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        field.setAccessibilityLabel(label)
        field.isEnabled = enabled
        field.placeholderString = prompt
        if field.stringValue != text { field.stringValue = text }
    }
}
