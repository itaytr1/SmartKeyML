import SwiftUI
import UIKit

/// Entry point (`NSExtensionPrincipalClass`) for the SmartKey ML iOS Keyboard Extension.
public final class KeyboardViewController: UIInputViewController {
    private var viewModel: KeyboardViewModel!
    private var hostingController: UIHostingController<KeyboardRootView>?

    public override func viewDidLoad() {
        super.viewDidLoad()

        viewModel = KeyboardViewModel()
        viewModel.textProxy = textDocumentProxy
        viewModel.needsInputModeSwitchKey = needsInputModeSwitchKey
        viewModel.onNextKeyboard = { [weak self] in
            self?.advanceToNextInputMode()
        }

        let rootView = KeyboardRootView(viewModel: viewModel)
        let host = UIHostingController(rootView: rootView)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear

        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let heightConstraint = host.view.heightAnchor.constraint(equalToConstant: 260)
        heightConstraint.priority = UILayoutPriority(999)

        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            heightConstraint
        ])

        hostingController = host
        viewModel.syncWithTextProxy()
    }

    public override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        viewModel?.needsInputModeSwitchKey = needsInputModeSwitchKey
    }

    public override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
    }

    public override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        viewModel?.textProxy = textDocumentProxy
        viewModel?.syncWithTextProxy()
    }
}
