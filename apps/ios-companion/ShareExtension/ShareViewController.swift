import UIKit
import SwiftUI

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(red: 0.04, green: 0.06, blue: 0.05, alpha: 1.0)

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let rootView = ShareNavigationView(
            extensionItems: items,
            onComplete: { [weak self] in
                self?.completeExtension()
            },
            onCancel: { [weak self] in
                self?.cancelExtension()
            },
            onOpenInboxURL: { [weak self] inboxURL in
                self?.openHostInboxURL(inboxURL) {
                    self?.completeExtension()
                }
            }
        )

        let host = UIHostingController(rootView: rootView)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }

    private func completeExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private func cancelExtension() {
        let err = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        extensionContext?.cancelRequest(withError: err)
    }

    /// Opens `joatbrain://navigation/inbox` when the main app is cold or glasses are disconnected,
    /// keeping `APPLICATION_EXTENSION_API_ONLY = YES` clean (zero `UIApplication.shared` symbol usage).
    private func openHostInboxURL(_ url: URL, completion: @escaping () -> Void) {
        let modernSel = NSSelectorFromString("openURL:options:completionHandler:")
        let legacySel = NSSelectorFromString("openURL:")

        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: modernSel) {
                typealias OpenModernIMP = @convention(c) (
                    AnyObject,
                    Selector,
                    NSURL,
                    NSDictionary,
                    @escaping (Bool) -> Void
                ) -> Void
                let imp = current.method(for: modernSel)
                let fn = unsafeBitCast(imp, to: OpenModernIMP.self)
                fn(current, modernSel, url as NSURL, NSDictionary()) { _ in
                    DispatchQueue.main.async { completion() }
                }
                return
            }
            if current.responds(to: legacySel) {
                _ = current.perform(legacySel, with: url)
                completion()
                return
            }
            responder = current.next
        }

        if let ctx = extensionContext {
            ctx.open(url) { _ in
                DispatchQueue.main.async { completion() }
            }
        } else {
            completion()
        }
    }
}
