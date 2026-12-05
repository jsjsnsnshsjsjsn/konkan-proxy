//
//  L10n.swift
//  ApexAgent
//
//  Bilingual string table. Kurdish Sorani first-class, English fallback.
//  Keeping this in code (rather than .strings files) makes the RTL review
//  trivial: every key sits next to both languages.
//

import Foundation

enum L10n {

    // Tabs
    static var tabChat: String { pick("چات", "Chat") }
    static var tabWorkspace: String { pick("شوێنی کار", "Workspace") }
    static var tabFiles: String { pick("فایلەکان", "Files") }
    static var tabSettings: String { pick("ڕێکخستن", "Settings") }

    // Sessions
    static var newSession: String { pick("گفتوگۆی نوێ", "New session") }
    static var recentSessions: String { pick("گفتوگۆکان", "Sessions") }
    static var noSessions: String { pick("هێشتا گفتوگۆ نییە", "No sessions yet") }
    static var searchSessions: String { pick("گەڕان", "Search") }

    // Composer
    static var composerPlaceholder: String {
        pick("داواکارییەکەت بنووسە… بۆ نموونە: ٣٠ وێنە و ١٥ ڤیدیۆ شیکاری بکە و ڕاپۆرتێکی PDF دروست بکە",
             "Ask for anything… e.g. analyse 30 photos + 15 videos and produce a PDF report")
    }
    static var send: String { pick("ناردن", "Send") }
    static var stop: String { pick("وەستان", "Stop") }
    static var attach: String { pick("هاوپێچ", "Attach") }
    static var voice: String { pick("دەنگ", "Voice") }
    static var thinking: String { pick("بیرکردنەوە", "Thinking") }

    // Attachments
    static var images: String { pick("وێنە", "Images") }
    static var videos: String { pick("ڤیدیۆ", "Videos") }
    static var files: String { pick("فایل", "Files") }
    static var limitReached: String { pick("سنوور پڕبووە", "Limit reached") }
    static var clearAttachments: String { pick("سڕینەوە", "Clear") }

    // Workspace
    static var workspaceChat: String { pick("چات", "Chat") }
    static var workspaceTerminal: String { pick("تێرمیناڵ", "Terminal") }
    static var workspaceBrowser: String { pick("وێبگەڕ", "Browser") }
    static var workspaceFiles: String { pick("بەرهەمەکان", "Artifacts") }
    static var noTerminalOutput: String { pick("هێشتا هیچ نەکراوە", "Nothing yet") }
    static var noBrowserFrames: String { pick("وێنەی وێبگەڕ نییە", "No browser frames") }

    // Approval
    static var approvalTitle: String { pick("پێداچوونەوە پێویستە", "Approval required") }
    static var approve: String { pick("ڕێگەپێدان", "Approve") }
    static var deny: String { pick("ڕەتکردنەوە", "Deny") }
    static var approvalDetails: String { pick("وردەکاری", "Exact action") }

    // Files
    static var vaultEmpty: String { pick("هێشتا فایلێک دروست نەکراوە", "No files yet") }
    static var share: String { pick("هاوبەشکردن", "Share") }
    static var preview: String { pick("پێشبینین", "Preview") }
    static var delete: String { pick("سڕینەوە", "Delete") }

    // Settings
    static var settingsProviders: String { pick("دابینکەرانی AI", "AI Providers") }
    static var settingsTools: String { pick("ئامرازەکان", "Tools") }
    static var settingsRouter: String { pick("ڕێنیشاندەری مۆدێل", "Model Router") }
    static var settingsAgent: String { pick("ئاژەنت", "Agent") }
    static var settingsMemory: String { pick("بیرەکە", "Memory") }
    static var settingsBudget: String { pick("بودجە", "Budget") }
    static var settingsBackend: String { pick("سێرڤەری تایبەت", "Self-Hosted Backend") }
    static var settingsLanguage: String { pick("زمان", "Language") }
    static var save: String { pick("پاشەکەوت", "Save") }
    static var saved: String { pick("پاشەکەوتکرا", "Saved") }
    static var notConfigured: String { pick("ڕێک نەخراوە", "Not configured") }
    static var configured: String { pick("ڕێکخراوە", "Configured") }

    // Cost
    static var estimatedCost: String { pick("تێچووی خەمڵێنراو", "Estimated cost") }
    static var runAnyway: String { pick("بەردەوامبە", "Continue") }
    static var cancel: String { pick("پاشگەزبوونەوە", "Cancel") }

    // State
    static var stateReady: String { pick("ئامادە", "Ready") }
    static var statePlanning: String { pick("پلان دادەڕێژێت", "Planning") }
    static var stateRunning: String { pick("کار دەکات", "Working") }
    static var stateApproval: String { pick("چاوەڕوانی ڕێگەپێدان", "Awaiting approval") }
    static var stateDone: String { pick("تەواو", "Done") }
    static var stateFailed: String { pick("شکست", "Failed") }

    // MARK: - Selection

    /// Reads the persisted language directly. `AppSettings` writes this key on
    /// every change, so the value is always current, and this stays callable
    /// from any isolation context (views, tool output, log formatting).
    private static var currentLanguage: AppLanguage {
        let raw = UserDefaults.standard.string(forKey: "settings.appLanguage") ?? ""
        return AppLanguage(rawValue: raw) ?? .kurdish
    }

    private static func pick(_ kurdish: String, _ english: String) -> String {
        currentLanguage == .kurdish ? kurdish : english
    }
}
