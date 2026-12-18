// Labels copied from pocket-mycmux/web/strings.ja.js.
enum Copy {
    static func tabState(_ value: String, canonical: String? = nil) -> String {
        var row = SessionRow(status: value); row.uiState = canonical
        return SessionPreview.statusLabel(row)
    }
    static func agentName(_ value: String) -> String {
        switch value {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "claude-codex", "claude-codex-open": "claude-codex"
        case "grok": "Grok"
        case "agy", "antigravity": "Antigravity"
        case "none", "shell": "端末"
        default: value.isEmpty ? "" : "エージェント"
        }
    }
    static let situationRecent = "最近"
    static let situationWaiting = "要確認"
    static let situationWorking = "動いている"
    // Alive with nothing in hand. Nobody is being asked anything here - that
    // is 返事待ち - and nothing is wrong, which is why it is not 止まって見える.
    static let situationAwake = "入力待ち"
    static let situationStalled = "止まって見える"
    static let situationStopped = "止まっている・終わった"
    static let situationTerminals = "端末"
    static let situationNothingWaiting = "要確認はありません"
    static let situationEmpty = "タブがありません"
    static let setupTitle = "接続先を設定してください"
    static let setupBody = """
        このアプリは、あなたが動かしている mycmux サーバーに繋いで使います。\
        まだどこにも繋がっていないので、設定を開いて「接続先」にサーバーの URL を入れてください。\
        成果物を見るときは「ハブ」の URL も同じように入れます。
        """
    static let setupButton = "設定を開く"
    static let composePlaceholder = "メッセージ"
    // The seat is asking; its keyboard answers the question, so nothing else can go.
    static let answerFirst = "先に質問に答えてください"
    static let documentAsk = "指示"
    static let documentAskDestination = "送り先"
    static let documentAskHarness = "ハーネス"
    static let documentAskClaude = "Claude"
    static let documentAskCodex = "Codex"
    static let documentAskPlaceholder = "この資料への指示"
    static let documentAskReference = "末尾に付く:"
    static let documentAskSend = "送る"
    static let documentAskClose = "閉じる"
    static func documentAskDelivered(_ target: String) -> String { "\(target) に送りました" }
    static func documentAskReserved(_ target: String) -> String { "\(target) の順番待ちにしました" }
    static let documentAskOpenTalk = "トークを開く"
    static let documentAskStorageFailed = "新しいトークに指示を保存できませんでした。「新しいタブ」で未送信のトークを確認してください。"
    static let launchQueueFull = "起動中・未送信のトークが上限に達しました。「起動中・未送信のトーク」で不要なトークを片付けてください。別の PC のトークは、接続先を切り替えると表示されます。"

    static let seatEntryModel = "モデル"
    static let seatEntryEffort = "思考量"
    static let seatEntryDefault = "既定"
    static let seatEntryLoading = "モデルと作業先を読み込んでいます"
    static let seatEntryMenuLoading = "モデルを読み込んでいます"
    static let seatEntryMenuFailed = "起動できるモデルと思考量を取得できませんでした。"
    static let seatEntryWorkspaceMissing = "起動先のワークスペースまたは作業フォルダを確認できませんでした。"
    static let seatEntryDryRun = "DRY のため、PC に席は立てていません。"

    static let research = "調べる"
    static let researchQuery = "調べたいこと"
    static let researchDepth = "深さ"
    static let researchQuick = "簡単"
    static let researchQuickDetail = "短く答える（目安 10 分）"
    static let researchDeep = "深く"
    static let researchDeepDetail = "深く掘る（目安 90 分）"
    static let researchInsight = "洞察まで"
    static let researchInsightDetail = "理論まで組み立てる（目安 3 時間）"
    static let researchSubmit = "頼む"
    static let researchResume = "さっきの調べものへ"
    static let researchStartNew = "新しく頼む"
    static let researchStartNewNote = "PC の席は止めません。"
    static let researchWaiting = "席を立てています"
    static let researchLaunchFailed = "PC に調べる席を立てられませんでした。"
    static let researchTooManyActive = "調べる仕事がすでに 3 件動いています。空きができてから頼んでください。"
    static let researchConnectionFailed = "PC との通信に失敗しました。接続を確認してください。"
    static let researchTimedOut = "席の準備を確認できませんでした。"
    static let researchCanceled = "この調査は取り消されました。"
    static let researchInvalidQuery = "調べたいことを 1,000 文字までで入力してください。"
    static let researchSpecRejected = "選んだモデルまたは思考量を PC で使えませんでした。"
    static let researchNotFound = "その調べものは PC に見つかりませんでした"
    static let researchStartNotFound = "PC で受け付けられたか確かめられませんでした。PC の席の一覧を見てから頼み直してください"
    static let researchAnotherAttempt = "別の調べものが保存されています。「調べる」を開き直して確認してください。"
    static let researchStartUnconfirmed = "調べものを受け付けたか確かめられませんでした。「さっきの調べものへ」で PC を確認できます。"
    static let researchInterrupted = "PC で調べものが中断されました。"
    static let researchFailed = "PC で調べものが止まりました。"
    static let researchJobTimedOut = "PC で調べものの実行時間を超えました。"
    static let researchSeatExited = "PC の調べものの席が終了しました。"
    static let researchFinished = "調べものは完了しましたが、開ける席が見つかりませんでした。"
    static func researchStopped(_ code: String) -> String { "PC で調べものが止まりました (\(code))" }
    static let researchAttach = "画像を付ける"
    static let researchAttachPick = "写真を選ぶ"
    static let researchAttachPaste = "画像を貼り付け"
    static let researchAttachRemove = "この画像を外す"
    static let researchAttachUploading = "画像を PC へ送っています"
    static let researchAttachHint = "画像は 4 枚まで。長押しの「ペースト」でも付けられます。"
    static let researchAttachTooLarge = "画像が大きすぎて送れません（縮小後 4 MB まで）。"
    static let researchAttachFailed = "画像を PC へ送れませんでした。もう一度付けてください。"
    static let researchInvalidImages = "画像を PC で受け取れませんでした。付け直してから頼んでください。"

    static let notDispatched = "送信していません。"

    // A send says only
    // 送信中 or 送信済み. A message the PC is holding back (a reservation on the
    // server) is still 送信中; the word 予約 is not shown.
    static func sendHeadline(_ message: TalkLocalMessage) -> String {
        if message.ambiguous { return "届いたか確かめられませんでした" }
        if message.status == "sendFailed", let reason = message.reasonLine {
            if !message.dispatched && reason.hasPrefix(notDispatched) { return reason }
            return "送れませんでした — \(reason)"
        }
        return switch message.status {
        case "sending", "reserved": "送信中"
        case "sendFailed": "送れませんでした"
        case "delivered": "送信済み"
        case "expired": sendExpired
        case "canceled": "送信をやめました"
        default: message.status
        }
    }
    static let sendExpired = "送れませんでした（24 時間たちました）"
    /// Said under a send that has waited a while, and only when something on the PC
    /// ends the wait. Waits that end by themselves stay plain 送信中.
    static func sendWaitReason(_ code: String?) -> String? {
        switch code {
        case "questionOpen": "PC で質問に答えると届きます"
        case "seatBusy": "PC の入力欄の書きかけが空くと届きます"
        case "seatNotRunning", "seatStarting": "席が動き出すと届きます"
        // Review 2026-12-11: these can last until something on the PC changes too.
        case "statusUnreadable": "PC の席の様子を読めるようになると届きます"
        case "bridgeUnavailable": "PC の mycmux が応答すると届きます"
        default: nil
        }
    }
    static func sendUnconfirmedReason(_ code: String?) -> String {
        switch code {
        case "enterUnconfirmed": "送信の確定 (Enter) を確かめられませんでした"
        case "promptUnidentified": "入力欄を見つけられませんでした"
        case "textRemains": "文が入力欄に残っています"
        case "agyDeliveryUnconfirmed": "Antigravity の履歴を確認してください"
        case "bridgeUnavailable": "mycmux が応答しません"
        default: "履歴を確認してください"
        }
    }
    static func talkTerminalFallback(_ reason: String?) -> String {
        switch reason {
        case "agyConversationUnbound": "この席の会話を確認できないため、端末の画面を表示しています"
        case "agyRecordMissing": "Antigravity の会話ログがまだ見つかりません"
        case "agyRecordBusy": "Antigravity の会話ログを読み取れるまで、端末の画面を表示します"
        case "agyRecordUnsupported": "この版の Antigravity の会話ログは読み取れません"
        default: "会話ログが PC 側で見つからないため、画面表示に切り替えました"
        }
    }
    static let agyConversationChanged = "PC で会話が切り替わりました。内容を確かめてから、もう一度送ってください。"
    static let agyOperationChanged = "送信内容が前回の送信と異なります。履歴を確認してから、もう一度送ってください。"
    static let agyDeliveryUnconfirmed = "送った文が届いたか確かめられませんでした。PC の履歴を確認してください。"
    static let answerKeyUnconfirmed = "PC で回答が届いたか確かめられませんでした。PC の画面を確認してください。"
    static func agySendRefusal(_ error: String) -> String? {
        switch error {
        case "termNotReady": "席の入力欄がまだ使えません"
        case "sendUnavailableShell": "席が端末に戻ったため送れません"
        case "termRateLimited": "続けて送信しました。少し待ってください"
        case "unsupportedType": "Antigravity の席には画像を添付できません"
        default: nil
        }
    }
    static func sendHTTPReason(status: Int, error: String, code: String?) -> String? {
        if status == 503 && error == "bridgeUnavailable" { return "mycmux が応答しません" }
        if status == 404 && error == "sessionNotAllowed" { return "この席が見つかりません" }
        if (status == 429 || status == 507) && code == "reservationQuota" { return "送信待ちがいっぱいです" }
        return nil
    }
    static func reservationFailureReason(_ reason: String?) -> String {
        switch reason {
        case "target gone": "席が見つかりません"
        case "delivery interrupted; terminal result uncertain": "届いたか確かめられませんでした"
        case "bridgeUnavailable": "mycmux が応答しません"
        case "enter delivery was not confirmed": sendUnconfirmedReason("enterUnconfirmed")
        case "current input line was not identified": sendUnconfirmedReason("promptUnidentified")
        case "sent text remains in the input prompt": sendUnconfirmedReason("textRemains")
        // 2026-12-11 server: a written send that Claude never recorded in three minutes.
        case "notDelivered": "PC で受け取られませんでした"
        case "delivery not confirmed": "届いたか確かめられませんでした"
        default: "履歴を確認してください"
        }
    }
    static func reservationStatus(_ record: TalkReservation) -> String {
        switch record.status {
        case "pending", "delivering": "送信中"
        case "delivered": "送信済み"
        case "failed": "送れませんでした — \(reservationFailureReason(record.reason))"
        case "expired": sendExpired
        default: record.status
        }
    }
    // Renaming a seat from the talk screen (the name is the mycmux tab's label).
    static let renameMenu = "名前を変える"
    static let renameTitle = "席の名前を変える"
    static let renameField = "席の名前"
    static let renameSave = "保存"
    static let renameCancel = "キャンセル"
    static func renameHint(_ check: SeatRename.Check, limit: Int = SeatRename.maxLength) -> String {
        switch check {
        case .valid(let label): "\(label.unicodeScalars.count) / \(limit) 文字"
        case .empty: "名前を入れてください"
        case .tooLong: "\(limit) 文字までです"
        case .control: "改行や制御文字は使えません"
        }
    }
    static func renameFailure(_ failure: SeatRenameFailure) -> String {
        switch failure {
        case .invalidLabel: "この名前は使えないため、元の名前に戻しました"
        case .notAllowed: "この席の名前は変えられないため、元の名前に戻しました"
        case .renameFailed: "PC で名前を変えられなかったため、元の名前に戻しました"
        case .unavailable, .other: renameUncertain
        }
    }
    /// The request may or may not have reached the PC, so no name is claimed.
    static let renameUncertain = "名前の変更が届いたか分かりません。一覧を読み直しています"
    static let renameBusy = "前の名前の変更がまだ終わっていません。少し待ってからもう一度お試しください"
}
