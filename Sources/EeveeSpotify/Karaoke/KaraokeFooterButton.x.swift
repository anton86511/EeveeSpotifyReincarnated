import Combine
import EeveeSpotifyC
import Orion
import UIKit

struct KaraokeFooterGroup: HookGroup {}
struct InstrumentalNowPlayingGroup: HookGroup {}

extension Notification.Name {
    static let eeveeKaraokeLyricsChanged = Notification.Name("EeveeKaraokeLyricsChanged")
}

class KaraokeFooterUnitHook: ClassHook<UIViewController> {
    typealias Group = KaraokeFooterGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl18FooterElementsUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard #available(iOS 15.0, *), let root = target.viewIfLoaded else { return }
        KaraokeFooterButton.meter.measure { KaraokeFooterButton.attach(to: root) }
    }
}

@available(iOS 15.0, *)
enum KaraokeFooterButton {
    static let meter = PerfMeter("Karaoke][FooterButton")

    fileprivate static func capsuleConfiguration() -> UIButton.Configuration {
        var config: UIButton.Configuration
        if #available(iOS 26.0, *), KaraokeGlass.isEnabled {
            config = .glass()
        } else {
            config = .plain()
            config.background.backgroundColor = UIColor(white: 1, alpha: 0.15)
        }
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            return attributes
        }
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        return config
    }

    private static let button: UIButton = {
        var config = capsuleConfiguration()
        config.title = "karaoke_word_synced_button".localized
        let button = UIButton(configuration: config)
        button.overrideUserInterfaceStyle = .dark
        button.addAction(UIAction { _ in KaraokeOverlayPresenter.present() }, for: .primaryActionTriggered)
        return button
    }()

    private static let observer = NotificationCenter.default.addObserver(
        forName: .eeveeKaraokeLyricsChanged, object: nil, queue: .main
    ) { _ in update() }

    private static weak var row: UIStackView?

    static func attach(to root: UIView) {
        _ = observer
        if row?.isDescendant(of: root) != true {
            row = root.eeveeFirst(UIStackView.self, where: { $0.arrangedSubviews.count >= 2 })
        }
        guard let row else { return }
        let rowFrame = row.convert(row.bounds, to: root)
        if button.superview !== root { root.addSubview(button) }
        else if root.subviews.last !== button { root.bringSubviewToFront(button) }
        let size = button.intrinsicContentSize
        let frame = CGRect(x: root.bounds.midX - size.width / 2, y: rowFrame.midY - size.height / 2, width: size.width, height: size.height)
        if button.frame != frame { button.frame = frame }
        update()
    }

    private static func update() {
        // Keep the full-screen lyrics entry reachable even with the inline mini view enabled.
        button.isHidden = !KaraokeOverlayPresenter.isAvailableForCurrentTrack()
    }
}

class InstrumentalInformationUnitHook: ClassHook<UIViewController> {
    typealias Group = InstrumentalNowPlayingGroup
    static let targetName = PlayerInfoDeclutterHook.targetName

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard #available(iOS 16.0, *), let root = target.viewIfLoaded else { return }
        InstrumentalNowPlayingButton.attach(to: root)
    }
}

@available(iOS 16.0, *)
private final class InstrumentalNowPlayingButton {
    private static var rowKey: UInt8 = 0
    private let button = UIButton()
    private let container = UIView()

    static func attach(to root: UIView) {
        guard let row = root.eeveeFirst(UIStackView.self, where: {
            $0.axis == .horizontal && addToIndex(in: $0).map { $0 > 0 } == true
        }), let addToIndex = addToIndex(in: row) else { return }
        let control: InstrumentalNowPlayingButton
        if let existing = objc_getAssociatedObject(row, &rowKey) as? InstrumentalNowPlayingButton {
            control = existing
        } else {
            control = InstrumentalNowPlayingButton()
            objc_setAssociatedObject(row, &rowKey, control, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }

        if !row.arrangedSubviews.contains(where: { $0 === control.container }) {
            row.insertArrangedSubview(control.container, at: addToIndex)
        }
    }

    private static func addToIndex(in row: UIStackView) -> Int? {
        row.arrangedSubviews.firstIndex { $0.eeveeContainsClass("AddToButton") }
    }

    private let player = LiveInstrumentalSettings.shared
    private var changes: AnyCancellable?

    private init() {
        let side: CGFloat = 44
        container.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(button)
        let minimumHeight = container.heightAnchor.constraint(greaterThanOrEqualToConstant: side)
        minimumHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: side),
            minimumHeight,
            button.heightAnchor.constraint(equalToConstant: side),
            button.widthAnchor.constraint(equalTo: container.widthAnchor),
            button.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        button.overrideUserInterfaceStyle = .dark
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.player.setEnabled(!self.player.enabled)
        }, for: .primaryActionTriggered)
        changes = player.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        update()
    }

    private func update() {
        let enabled = player.enabled
        var config = KaraokeFooterButton.capsuleConfiguration()
        config.image = UIImage(systemName: enabled ? "mic.slash.fill" : "mic.slash")
        config.baseForegroundColor = enabled ? UIColor(red: 0.42, green: 0.93, blue: 0.58, alpha: 1) : .white
        config.contentInsets = .init(top: 0, leading: 0, bottom: 0, trailing: 0)
        button.configuration = config
        button.isSelected = enabled
        button.isEnabled = player.canToggle
        button.accessibilityLabel = "instrumental_title".localized
        button.accessibilityValue = (enabled ? "instrumental_switch_on" : "instrumental_switch_off").localized
    }
}

func activateKaraokeFooterButton() {
    if #available(iOS 16.0, *), EeveeInstrumentalAvailable() {
        if NSClassFromString(InstrumentalInformationUnitHook.targetName) != nil {
            InstrumentalNowPlayingGroup().activate()
        } else {
            eeveeLog("[EeveeSpotify][Instrumental] Information unit missing")
        }
    }


    // Availability is evaluated for each track; do not skip installing the hook based on
    // the source selected at startup (users can change it without relaunching).
    guard #available(iOS 15.0, *) else { return }
    let start = CFAbsoluteTimeGetCurrent()
    guard NSClassFromString(KaraokeFooterUnitHook.targetName) != nil else {
        eeveeLog("[EeveeSpotify][Karaoke] Footer button skipped: footer unit missing")
        return
    }
    KaraokeFooterGroup().activate()
    eeveeLog("[EeveeSpotify][Karaoke] Footer button active (%.2f ms)", (CFAbsoluteTimeGetCurrent() - start) * 1000)
}
