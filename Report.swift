import SwiftUI
import MessageUI

// Sending a report to the developer. Settings › Report an issue and the critical-error prompt both come here,
// so they send exactly the same email.

enum IssueReport {
    static let address = "3PupperStudiosSupport@proton.me"
    static var versionText: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "Talehold \(v) (\(b))"
    }
    static var subject: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return "Talehold issue report (v\(v))"
    }
    // What the email starts with. `attached`: the log goes with it. Otherwise the latest problems are written into it.
    @MainActor static func body(attached: Bool) -> String {
        var text = "What happened, and what did you expect to happen?\n\n\n\n"
        text += "──────────\nAdded by Talehold. Please leave this in.\n\(Log.summary())\n"
        if attached {
            text += "\nThe log is attached."
        } else {
            let problems = Log.recentProblems(8).map { String($0.prefix(220)) }
            text += problems.isEmpty ? "\nNo recent problems in the log." : "\nRecent problems:\n" + problems.joined(separator: "\n")
            text += "\n\n(The full log couldn’t be attached.)"
        }
        return text
    }
}

// Opens an email to support, with the log attached and the phone's details filled in. iOS never lets an app
// send mail by itself, so the person always sees the message and taps Send.
@MainActor enum IssueReporter {
    private static let delegate = MailDelegate()

    static func send() {
        Log.info(.app, "Issue report started")
        if MFMailComposeViewController.canSendMail(), let top = topController() {
            let data = Log.exportFile().flatMap { try? Data(contentsOf: $0) }
            let mail = MFMailComposeViewController()
            mail.mailComposeDelegate = delegate
            mail.setToRecipients([IssueReport.address])
            mail.setSubject(IssueReport.subject)
            mail.setMessageBody(IssueReport.body(attached: data != nil), isHTML: false)
            if let data { mail.addAttachmentData(data, mimeType: "text/plain", fileName: "Talehold-log.txt") }
            top.present(mail, animated: true)
            return
        }
        // No Mail account on this iPhone: open whatever handles email links, with the details in the message.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?")
        let subject = IssueReport.subject.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let body = IssueReport.body(attached: false).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        guard let url = URL(string: "mailto:\(IssueReport.address)?subject=\(subject)&body=\(body)") else { return noMailAlert() }
        UIApplication.shared.open(url, options: [:]) { accepted in
            if !accepted {
                Log.warn(.app, "No app accepted the mailto link")
                Task { @MainActor in noMailAlert() }
            }
        }
    }

    private static func noMailAlert() {
        guard let top = topController() else { return }
        let alert = UIAlertController(
            title: "Couldn’t open Mail",
            message: "Email \(IssueReport.address) and attach the log. Copy the address, then use Export Logs to share the log with your email app.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Copy Address", style: .default) { _ in
            MainActor.assumeIsolated { UIPasteboard.general.string = IssueReport.address }
        })
        alert.addAction(UIAlertAction(title: "Export Logs", style: .default) { _ in
            MainActor.assumeIsolated {
                if let url = Log.exportFile(), let top = topController() {
                    top.present(UIActivityViewController(activityItems: [url], applicationActivities: nil), animated: true)
                }
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        top.present(alert, animated: true)
    }

    // The screen in front, whatever is on top of it: a sheet, a full-screen cover or another alert.
    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

final class MailDelegate: NSObject, MFMailComposeViewControllerDelegate {
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        switch result {
        case .sent: Log.info(.app, "Issue report sent")
        case .saved: Log.info(.app, "Issue report saved as a draft")
        case .cancelled: Log.info(.app, "Issue report cancelled")
        case .failed: Log.warn(.app, "Issue report failed to send: \(Log.describe(error))")
        @unknown default: break
        }
        controller.dismiss(animated: true)
    }
}

// "Encountered Critical Error. Send report to developer?"
//
// Raised by `Log.critical`: a crash iOS tells us about, a session that ended while Talehold was on screen, or a
// failure the app can't recover from. It waits until Talehold is open and nothing else is being asked, and it asks
// at most once every six hours, so a problem that keeps happening doesn't turn into a pop-up on every launch.
// Everything that happens in between is still in the log, and goes out with the next report.
@MainActor enum CriticalPrompt {
    private static var pending = false
    private static var showing = false
    private static var retrying = false
    private static var tries = 0
    private static let quietHours = 6.0

    static var enabled: Bool { UserDefaults.standard.object(forKey: "askCriticalReport") as? Bool ?? true }

    static func raise() {
        guard enabled else { return }
        let last = UserDefaults.standard.double(forKey: "criticalLastPrompt")
        guard Date().timeIntervalSince1970 - last > quietHours * 3600 else {
            Log.info(.app, "Not asking about this critical error: already asked in the last \(Int(quietHours)) hours")
            return
        }
        pending = true
        showIfPending()
    }

    static func showIfPending(afterRetry: Bool = false) {
        if !afterRetry { tries = 0 }
        guard pending, !showing, UIApplication.shared.applicationState == .active else { return }
        guard let top = IssueReporter.topController(), !(top is UIAlertController), !(top is MFMailComposeViewController) else {
            retry()   // the screens aren't up yet, or something else is being asked
            return
        }
        pending = false; tries = 0; showing = true
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "criticalLastPrompt")
        Log.info(.app, "Asking whether to send a report about a critical error")
        let alert = UIAlertController(title: "Encountered Critical Error", message: "Send report to developer?", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Not Now", style: .cancel) { _ in
            MainActor.assumeIsolated { showing = false; Log.info(.app, "Critical error report declined") }
        })
        alert.addAction(UIAlertAction(title: "Send Report", style: .default) { _ in
            MainActor.assumeIsolated {
                showing = false
                Log.info(.app, "Critical error report accepted")
                // Let this alert finish closing before the email comes up.
                Task { try? await Task.sleep(for: .milliseconds(400)); IssueReporter.send() }
            }
        })
        alert.preferredAction = alert.actions.last
        top.present(alert, animated: true)
    }

    private static func retry() {
        guard !retrying, tries < 15 else { return }
        retrying = true; tries += 1
        Task {
            try? await Task.sleep(for: .seconds(1))
            retrying = false
            showIfPending(afterRetry: true)
        }
    }
}
