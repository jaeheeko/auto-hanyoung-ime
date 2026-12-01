import Cocoa
import InputMethodKit
import Engine

/// 되돌리기(한/영) 키의 뜻은 상황에 따라 다르다. 한/영 키를 언어가 바뀌는 자리마다 누르던 습관과 충돌하지 않게 한다.
///   어절 중간에서 한 번     → 여기서 언어가 바뀐다. 앞부분은 보이는 대로 고정, 뒤는 반대 언어
///   어절 끝에서 한 번        → 다음 어절은 반대 언어로 시작한다. 스페이스를 쳐도 힌트가 다음 어절까지 이어진다
///   어절 사이(빈 상태) 한 번 → 다음 어절은 마지막으로 치거나 지운 글자와 반대 언어로 시작한다
///   "반대"의 기준은 마지막으로 치거나 지운 글자의 언어다(`lastTail`). 지운 뒤 누르면 지운 글자가 기준이다.
///   어느 쪽이든 한 번 톡은 커서 옆에 A/한 말풍선으로 잠깐 보인다. 힌트는 다음 한 어절에만 적용된다.
///   빈 상태에서 두 번 연타  → 커서 앞(또는 커서가 닿은) 어절을 다음 가설로
///   선택 영역이 있을 때     → 선택한 글자를 반대 언어로
/// 되돌리기 키 없이 어절을 지우고 같은 키열을 다시 치면, 언어가 틀렸다고 보고 다음 가설로 바꾼다(원래 판정 격차가 작을 때만).
@objc(HanyoungInputController)
public final class HanyoungInputController: IMKInputController {
    /// 어절 중간에서 가른 앞부분. 글자는 가른 시점에 보이던 대로 고정된다.
    private struct Segment { let keys: String; let text: String; let label: Label }

    private var buffer: [Character] = []          // 조합 중인 현재 구간의 키 (대소문자 유지)
    private var fixed: [Segment] = []             // 앞서 가른 구간들
    private var displayed: Label? = nil           // 현재 구간을 marked text로 보여 주는 가설
    private var forced: Set<Label>? = nil         // 현재 구간에 허용된 가설 (되돌리기 키·힌트로 제한)
    private var forcedByHint = false              // forced가 어절 사이 한 번 톡(힌트)에서 왔는지. 습관 누름일 수 있어 학습하지 않는다
    private var tappedAtEnd = false               // 어절 중간 톡 뒤 아무것도 안 친 상태. 이대로 확정되면 톡의 뜻이 다음 어절로 넘어간다
    private var pendingAllowed: Set<Label>? = nil // 빈 상태에서 톡: 다음 어절이 시작할 언어
    private var prevLabel: Label? = nil           // 직전 어절 라벨 (문맥 사전확률)
    private var lastTail: Label = .ko             // 마지막으로 치거나 지운 글자의 언어. 한/영 힌트의 기준
    private var lastCommit: (text: String, keys: String, label: Label, margin: Double)? = nil
    private var lastCommitAt = Date.distantPast
    private var deletedAfterCommit = 0            // 빈 상태에서 백스페이스로 지운 글자 수. 직전 어절을 정확히 지웠는지 본다
    private var retype: (keys: String, label: Label, margin: Double, tried: [Label])? = nil  // 지운 어절. 같은 키열을 다시 치면 다음 가설로
    private var forcedByRetype = false
    private var retypeTried: (keys: String, tried: [Label])? = nil  // 같은 키열을 거듭 다시 칠 때 이미 보여 준 가설들
    /// 재입력으로 바뀐 어절의 학습은 사용자가 그 어절을 지우지 않고 다음으로 넘어갔을 때 한다.
    /// 바로 학습하면 뒤집을 때마다 점수가 쌓여 격차가 커지고, 몇 번 돌기도 전에 재입력이 막힌다(duro 사례).
    private var pendingLearn: (keys: String, label: Label)? = nil
    private static let retypeWindow: TimeInterval = 20
    private var lastTap: Date? = nil              // 되돌리기 키 연타 판정
    private var toggleDown = false                // 조합키형 되돌리기 키가 눌린 상태
    /// 실행기 앱(`directApps`)에서 현재 어절을 조합 없이 앱에 바로 넣은 글자 수. 0보다 크면 영어로 바로 입력 중이다.
    private var directCount = 0
    private var otherKeyDuringToggle = false

    private static let doubleTapInterval: TimeInterval = 0.45
    private static let lookAround = 40            // 커서 주변 어절을 찾을 때 읽는 글자 수

    private var runtime: Runtime { Runtime.shared }
    private var notFound: NSRange { NSRange(location: NSNotFound, length: NSNotFound) }

    public override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.union(.flagsChanged).rawValue)
    }

    // MARK: - 이벤트

    public override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event, let client = sender as? IMKTextInput else { return false }
        let bundle = client.bundleIdentifier() ?? ""
        if runtime.config.disabledApps.contains(bundle) { return false }

        switch event.type {
        case .flagsChanged:
            return handleFlags(event, client)
        case .keyDown:
            return handleKey(event, client)
        default:
            return false
        }
    }

    private func handleFlags(_ event: NSEvent, _ client: IMKTextInput) -> Bool {
        guard runtime.config.toggleKeyCodes.contains(event.keyCode) else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let pressed = flags.contains(.command) || flags.contains(.option)
        if pressed {
            toggleDown = true
            otherKeyDuringToggle = false
        } else if toggleDown {
            toggleDown = false
            if !otherKeyDuringToggle { toggle(client) }
        }
        return false
    }

    private func handleKey(_ event: NSEvent, _ client: IMKTextInput) -> Bool {
        if toggleDown { otherKeyDuringToggle = true }
        // 일반 키를 되돌리기 키로 쓰는 경우(예: 오른쪽 ⌘를 F18로 바꿔 한/영 키로 쓰던 설정). 시스템의
        // 입력 소스 전환 단축키가 같은 키에 걸려 있으면 여기까지 오지 않으니 그 단축키는 꺼야 한다.
        if runtime.config.toggleKeyCodes.contains(event.keyCode) {
            toggle(client)
            return true
        }
        lastTap = nil
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            commit(client)
            pendingAllowed = nil
            if event.keyCode == 51 { noteDeletedLanguage(client) }
            if event.keyCode == 51, flags == [.option], let lc = lastCommit, endsWithLastCommit(client, lc.text) {
                deletedAfterCommit = (lc.text as NSString).length + 1   // ⌥⌫는 앞 어절(과 공백)을 지운다
            } else {
                flushPendingLearn()
                lastCommit = nil
            }
            return false
        }

        switch event.keyCode {
        case 51, 117:  // delete, forward delete
            tappedAtEnd = false
            if directCount > 0 {
                // 바로 입력한 글자는 앱이 지운다. 판정은 다음 글자를 칠 때 다시 본다.
                buffer.removeLast()
                directCount = buffer.count
                if buffer.isEmpty { displayed = nil }
                lastTail = .en
                return false
            }
            if !buffer.isEmpty {
                buffer.removeLast()
                // 조합 중인 어절을 다 지웠으면 지운 글자(보이던 가설)의 언어가 다음 한/영 키의 기준이다
                if buffer.isEmpty, fixed.isEmpty, let shown = displayed { lastTail = Self.tail(shown) }
            } else if let last = fixed.popLast() {
                // 가른 구간 안으로 지워 들어간다: 그 구간을 다시 조합 중으로 되돌린다
                buffer = Array(last.keys)
                forced = [last.label]
                buffer.removeLast()
            } else {
                // 확정된 글자를 지운다. 직전 어절을 정확히 지우고 같은 키열을 다시 치면 언어를 바꿔 준다.
                deletedAfterCommit += 1
                if let lc = lastCommit, deletedAfterCommit > (lc.text as NSString).length + 1 { lastCommit = nil }
                pendingAllowed = nil
                noteDeletedLanguage(client)
                return false
            }
            applyRetype(client)
            updateMarked(client)
            return true
        case 36, 76:   // return, enter
            commit(client)
            flushPendingLearn()
            prevLabel = nil
            lastCommit = nil
            pendingAllowed = nil
            return false
        case 48, 53:   // tab, escape
            commit(client)
            flushPendingLearn()
            lastCommit = nil
            pendingAllowed = nil
            return false
        case 123...126, 115, 119, 116, 121:  // arrows, home, end, page up/down
            commit(client)
            flushPendingLearn()
            prevLabel = nil
            lastCommit = nil
            pendingAllowed = nil
            return false
        default:
            break
        }

        guard let chars = event.characters, chars.count == 1, let ch = chars.first else {
            commit(client)
            pendingAllowed = nil
            return false
        }
        if Self.isWordChar(ch) {
            if buffer.isEmpty, fixed.isEmpty, let p = pendingAllowed {
                forcedByHint = true
                // 한/영 힌트가 걸려 있으면 새 어절은 그 언어로 시작한다. 사용자가 직접 고른 언어라 재입력 추측보다 앞선다.
                forced = p
                pendingAllowed = nil
                HintBubble.shared.hide()
                if deletedAfterCommit > 0 { pendingLearn = nil }
                deletedAfterCommit = 0
                retype = nil
            } else if buffer.isEmpty, fixed.isEmpty { startRetypeIfDeleted() }
            tappedAtEnd = false
            buffer.append(ch)
            applyRetype(client)
            updateMarked(client)
            return true
        }
        // 공백·숫자·문장부호: 어절 경계. 확정하고 키는 앱에 넘긴다.
        // 어절 끝에서 톡한 뒤 스페이스를 쳤으면(한/영 키 뒤 스페이스 습관) 힌트가 다음 어절로 넘어간다.
        // 조합 중이 아니었으면 걸려 있던 힌트를 그대로 둔다(톡 → 스페이스 → 단어).
        let wasComposing = !buffer.isEmpty || !fixed.isEmpty
        let carried = commit(client)
        if wasComposing { pendingAllowed = carried }
        return false
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        (ch.isLetter && ch.isASCII) || ch == "'"
    }

    // MARK: - 가설 선택

    private func bias(_ client: IMKTextInput, keys: String) -> [Label: Double] {
        var b = runtime.config.appBias[client.bundleIdentifier() ?? ""] ?? [:]
        for (l, v) in runtime.userDict.bias(for: keys, weight: runtime.config.userDictWeight,
                                            maxCount: runtime.config.userDictMaxCount) {
            b[l, default: 0] += v
        }
        return b
    }

    private func decide(_ client: IMKTextInput, keys: String, final: Bool) -> Decision {
        runtime.classifier.decide(keys, prev: prevLabel?.rawValue ?? "BR",
                                  bias: bias(client, keys: keys), final: final)
    }

    /// 허용된 가설 중 가장 좋은 것. 제한이 없으면 1위, 단 표시 중인 가설은 히스테리시스로 지킨다.
    private func pick(_ d: Decision, hysteresis: Bool) -> Label {
        if let f = forced {
            let allowed = f.filter { d.texts[$0] != nil }
            if let best = allowed.max(by: { d.scores[$0]! < d.scores[$1]! }) { return best }
        }
        if hysteresis, let cur = displayed, cur != d.label, let curScore = d.scores[cur], d.texts[cur] != nil,
           d.scores[d.label]! - curScore < runtime.config.hysteresis {
            return cur
        }
        return d.label
    }

    /// 가설을 점수 순으로 돌 때 `after` 다음 것. 1위였다면 2위, 그다음 3위, 다시 1위.
    private static func nextLabel(_ d: Decision, after: Label) -> Label {
        let order = d.texts.keys.sorted { d.scores[$0]! > d.scores[$1]! }
        guard let i = order.firstIndex(of: after) else { return order[0] }
        return order[(i + 1) % order.count]
    }

    /// 이 언어로 끝난 뒤 "반대 언어"로 시작하는 가설들. 영어 뒤는 한국어, 한국어 뒤는 영어 또는 영어+조사.
    private static func startsOpposite(of label: Label) -> Set<Label> {
        switch label {
        case .en: return [.ko]
        case .ko, .mix: return [.en, .mix]
        }
    }

    private static func tail(_ label: Label) -> Label { label == .mix ? .ko : label }

    /// 확정된 글자를 지우기 직전에 부른다. 커서 앞 글자(공백·문장부호는 건너뜀)의 언어를 다음 한/영 키의 기준으로 삼는다.
    /// 앱이 주변 글자를 알려 주지 않으면 기준을 그대로 둔다.
    private func noteDeletedLanguage(_ client: IMKTextInput) {
        let sel = client.selectedRange()
        guard sel.location != NSNotFound, sel.location > 0 else { return }
        let n = min(sel.location, 16)
        guard let before = client.attributedSubstring(from: NSRange(location: sel.location - n, length: n))?.string else { return }
        for ch in before.reversed() {
            if let l = Self.language(of: ch) { lastTail = l; return }
        }
    }

    private static func language(of ch: Character) -> Label? {
        guard let u = ch.unicodeScalars.first?.value else { return nil }
        if (0xAC00...0xD7A3).contains(u) || (0x3131...0x318E).contains(u) || (0x1100...0x11FF).contains(u) { return .ko }
        if ch.isASCII, ch.isLetter { return .en }
        return nil
    }

    // MARK: - 조합 표시

    private func updateMarked(_ client: IMKTextInput) {
        let prefix = fixed.map(\.text).joined()
        guard !buffer.isEmpty else {
            displayed = nil
            if prefix.isEmpty {
                client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: notFound)
            } else {
                setMarked(client, prefix)
            }
            return
        }
        let d = decide(client, keys: String(buffer), final: false)
        let label = pick(d, hysteresis: true)
        if isDirectApp(client), fixed.isEmpty {
            if label == .en, directCount <= buffer.count {
                // 영어: 아직 안 넣은 글자만 바로 넣는다. 조합 중이던 글자가 있으면(directCount 0) 어절 전체를 넣어 그것을 대신한다.
                client.insertText(String(buffer[directCount...]), replacementRange: notFound)
                directCount = buffer.count
                displayed = .en
                return
            }
            if directCount > 0 {
                // 한국어 쪽으로 바뀌었다: 바로 넣은 글자를 조합 중 글자로 바꾼다
                let sel = client.selectedRange()
                let inserted = directCount   // 앱에 들어가 있는 글자 수. 방금 친 글자는 아직 없다
                if sel.location != NSNotFound, sel.length == 0, sel.location >= inserted {
                    directCount = 0
                    displayed = label
                    setMarked(client, d.texts[label] ?? d.text,
                              replacing: NSRange(location: sel.location - inserted, length: inserted))
                    return
                }
                // 앱이 커서 위치를 안 알려 주면 영어로 계속 바로 넣는다
                client.insertText(String(buffer[directCount...]), replacementRange: notFound)
                directCount = buffer.count
                displayed = .en
                return
            }
        }
        displayed = label
        setMarked(client, prefix + (d.texts[label] ?? d.text))
    }

    private func isDirectApp(_ client: IMKTextInput) -> Bool {
        runtime.config.directApps.contains(client.bundleIdentifier() ?? "")
    }

    /// 바로 넣은 영어 글자를 조합 중 글자로 되돌린다(되돌리기 키를 누를 때). 못 하면 그대로 확정된 것으로 둔다.
    private func leaveDirect(_ client: IMKTextInput) {
        guard directCount > 0 else { return }
        let n = directCount
        let sel = client.selectedRange()
        // 커서 위치를 모르면 바로 넣은 그대로 확정한다(directCount가 남아 있어 commit이 다시 넣지 않는다)
        guard sel.location != NSNotFound, sel.length == 0, sel.location >= n else { commit(client); return }
        directCount = 0
        displayed = .en
        setMarked(client, String(buffer), replacing: NSRange(location: sel.location - n, length: n))
    }

    private func setMarked(_ client: IMKTextInput, _ text: String, replacing: NSRange? = nil) {
        let attrs: [NSAttributedString.Key: Any] = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .markedClauseSegment: 0,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        client.setMarkedText(s, selectionRange: NSRange(location: s.length, length: 0), replacementRange: replacing ?? notFound)
    }

    // MARK: - 확정

    /// 확정한다. 어절 끝에서 톡한 채 확정됐으면(톡 뒤 아무것도 안 침) 그 톡의 뜻, 즉 다음 어절이 시작할 언어를 돌려준다.
    @discardableResult
    private func commit(_ client: IMKTextInput) -> Set<Label>? {
        guard !buffer.isEmpty || !fixed.isEmpty else { return nil }
        let carried = tappedAtEnd && buffer.isEmpty ? forced : nil
        var segments = fixed
        var model: Label? = nil
        var margin = 0.0
        let direct = directCount > 0 && fixed.isEmpty
        if !buffer.isEmpty {
            let keys = String(buffer)
            let d = decide(client, keys: keys, final: true)
            // 바로 입력한 어절은 이미 영어로 앱에 들어가 있다. 보이는 그대로 확정한다.
            let label = direct ? .en : pick(d, hysteresis: false)
            segments.append(Segment(keys: keys, text: direct ? keys : (d.texts[label] ?? d.text), label: label))
            model = d.label
            margin = d.margin
        }
        let text = segments.map(\.text).joined()
        let keys = segments.map(\.keys).joined()
        if !direct { client.insertText(text, replacementRange: notFound) }
        directCount = 0

        let last = segments.last!.label
        prevLabel = last
        lastTail = Self.tail(last)
        // 앞 어절이 재입력으로 바뀐 채 남아 있고 지금 다른 어절을 확정했으면, 그 결과를 받아들인 것이니 학습한다
        if let p = pendingLearn {
            if p.keys != keys { runtime.learn(p.keys, p.label) }
            pendingLearn = nil
        }
        if retypeTried?.keys != keys { retypeTried = nil }
        if segments.count == 1 {
            // 재입력으로 바꾼 어절은 격차 0으로 둬서 또 지우고 다시 치면 그다음 가설로 넘어간다
            lastCommit = (text, keys, last, forcedByRetype ? 0 : margin)
            if forcedByRetype {
                pendingLearn = (keys, last)
                retypeTried = (keys, (retype?.tried ?? [last]) + [last])
            } else if forced != nil, !forcedByHint, let m = model, m != last {
                // 되돌리기·가르기 취소로 모델과 다른 결과가 됐으면 사용자가 결과를 보고 고친 것이니 학습한다.
                // 어절 사이 한 번 톡(힌트)은 옛 습관으로 누른 것일 수 있어(menubar→ㅡ두ㅕㅠㅁㄱ) 학습하지 않는다.
                runtime.learn(keys, last)
            }
        } else {
            lastCommit = nil
            // 영어|한국어로 가른 어절은 혼합 어절로 학습한다
            if segments.count == 2, segments[0].label == .en, segments[1].label == .ko {
                runtime.learn(keys, .mix, split: segments[0].keys.count)
            }
        }
        runtime.log(["event": "commit", "app": client.bundleIdentifier() ?? "", "keys": keys,
                     "label": segments.map(\.label.rawValue).joined(separator: "+"), "text": text,
                     "forced": forced != nil || segments.count > 1, "model": model?.rawValue ?? "",
                     "margin": (margin * 10).rounded() / 10, "retype": forcedByRetype])
        lastCommitAt = Date()
        deletedAfterCommit = 0
        retype = nil
        buffer = []
        fixed = []
        displayed = nil
        forced = nil
        forcedByHint = false
        forcedByRetype = false
        tappedAtEnd = false
        return carried
    }

    public override func commitComposition(_ sender: Any!) {
        guard let client = sender as? IMKTextInput else { return }
        commit(client)
    }

    public override func deactivateServer(_ sender: Any!) {
        if let client = sender as? IMKTextInput { commit(client) }
        flushPendingLearn()
        prevLabel = nil
        lastCommit = nil
        pendingAllowed = nil
    }

    // MARK: - 지우고 다시 치기

    /// 새 어절의 첫 글자를 칠 때: 직전 어절을 정확히(어절 길이, 또는 +공백) 지운 뒤라면 재입력 후보로 삼는다.
    private func startRetypeIfDeleted() {
        defer { deletedAfterCommit = 0 }
        if deletedAfterCommit > 0 { pendingLearn = nil }   // 바뀐 어절을 지웠으면 받아들인 게 아니다
        guard runtime.config.retypeMargin > 0, let lc = lastCommit,
              Date().timeIntervalSince(lastCommitAt) < Self.retypeWindow else { retype = nil; return }
        let len = (lc.text as NSString).length
        guard deletedAfterCommit == len || deletedAfterCommit == len + 1 else { retype = nil; return }
        let tried = retypeTried?.keys == lc.keys ? retypeTried!.tried : [lc.label]
        retype = (lc.keys, lc.label, lc.margin, tried)
    }

    /// 보류된 재입력 학습을 확정한다. 그 어절을 지우는 중이었으면 버린다.
    private func flushPendingLearn() {
        if let p = pendingLearn, deletedAfterCommit == 0 { runtime.learn(p.keys, p.label) }
        pendingLearn = nil
    }

    /// 조합 중인 키열이 지운 어절과 같아지면 다음 가설로 강제한다. 더 치거나 달라지면 푼다.
    private func applyRetype(_ client: IMKTextInput) {
        guard let r = retype, fixed.isEmpty else { return }
        let keys = String(buffer)
        if keys == r.keys {
            guard r.margin < runtime.config.retypeMargin else { retype = nil; return }
            let d = decide(client, keys: keys, final: true)
            if let next = Self.nextValidLabel(d, keys: keys, after: r.label, tried: r.tried) {
                forced = [next]
                forcedByRetype = true
                forcedByHint = false
            }
        } else if forcedByRetype {
            forced = nil
            forcedByRetype = false
            if !r.keys.hasPrefix(keys) { retype = nil }
        } else if !r.keys.hasPrefix(keys) {
            retype = nil
        }
    }

    /// `after` 대신 보여 줄 가설. 반대 언어를 먼저(영어 duro → 여개, du개가 아니라), 그다음 점수 순.
    /// 이미 보여 준 가설(`tried`)은 뒤로 미루고, 한국어는 낱자모·잘못된 대문자가 없어야 한다(hello→ㅗ디ㅣㅐ 방지).
    private static func nextValidLabel(_ d: Decision, keys: String, after: Label, tried: [Label]) -> Label? {
        let byScore = d.texts.keys.sorted { d.scores[$0]! > d.scores[$1]! }
        let preferred: [Label]
        switch after {
        case .en: preferred = [.ko, .mix]
        case .ko: preferred = [.en, .mix]
        case .mix: preferred = byScore
        }
        let candidates = preferred.filter { l in
            guard l != after, d.texts[l] != nil else { return false }
            if l == .ko {
                let c = Hangul.compose(keys)
                if c.lone > 0 || c.shiftBad > 0 { return false }
            }
            return true
        }
        return candidates.first { !tried.contains($0) } ?? candidates.first
    }

    /// 캐럿 바로 앞 글자가 `text`(뒤에 공백 하나까지 허용)로 끝나는지
    private func endsWithLastCommit(_ client: IMKTextInput, _ text: String) -> Bool {
        let sel = client.selectedRange()
        guard sel.location != NSNotFound, sel.length == 0 else { return false }
        let n = (text as NSString).length + 1
        guard sel.location >= n - 1 else { return false }
        let start = max(0, sel.location - n)
        guard let before = client.attributedSubstring(from: NSRange(location: start, length: sel.location - start))?.string else { return false }
        return before.hasSuffix(text) || before.hasSuffix(text + " ")
    }

    // MARK: - 되돌리기 키

    private func toggle(_ client: IMKTextInput) {
        let now = Date()
        let quick = lastTap.map { now.timeIntervalSince($0) < Self.doubleTapInterval } ?? false
        lastTap = now
        leaveDirect(client)

        if !buffer.isEmpty {
            // 어절 중간: 여기서 언어가 바뀐다. 앞부분은 보이는 대로 고정하고 뒤는 반대 언어로.
            let keys = String(buffer)
            let d = decide(client, keys: keys, final: false)
            let label = displayed ?? pick(d, hysteresis: false)
            fixed.append(Segment(keys: keys, text: d.texts[label] ?? d.text, label: label))
            buffer = []
            displayed = nil
            forced = Self.startsOpposite(of: label)
            tappedAtEnd = true
            updateMarked(client)
            HintBubble.shared.show(forced!, near: client)
            return
        }
        if !fixed.isEmpty {
            // 가른 직후 다시 톡: 가르기를 취소하고 어절 전체를 다음 가설로
            let keys = fixed.map(\.keys).joined()
            let from = fixed.first!.label
            fixed = []
            buffer = Array(keys)
            let d = decide(client, keys: keys, final: false)
            forced = [Self.nextLabel(d, after: from)]
            updateMarked(client)
            return
        }

        // 조합 중이 아닐 때
        let sel = client.selectedRange()
        if sel.location != NSNotFound, sel.length > 0 {
            pendingAllowed = nil
            convert(client, range: sel)
            return
        }
        if quick {
            // 두 번 톡: 커서 앞(또는 커서가 닿은) 어절을 다음 가설로
            pendingAllowed = nil
            undoAtCaret(client, caret: sel)
            return
        }
        // 한 번 톡: 다음 어절은 반대 언어로 시작한다 (한/영 키 습관). 커서 옆에 A/한으로 잠깐 보인다.
        pendingAllowed = Self.startsOpposite(of: lastTail)
        HintBubble.shared.show(pendingAllowed!, near: client)
        runtime.log(["event": "hint", "app": client.bundleIdentifier() ?? "", "after": lastTail.rawValue])
    }

    private func undoAtCaret(_ client: IMKTextInput, caret sel: NSRange) {
        guard sel.location != NSNotFound, sel.length == 0 else { return }
        if let lc = lastCommit {
            let len = (lc.text as NSString).length
            if sel.location >= len {
                let range = NSRange(location: sel.location - len, length: len)
                if client.attributedSubstring(from: range)?.string == lc.text {
                    cycle(client, range: range, keys: lc.keys, from: lc.label)
                    return
                }
            }
        }
        // 방금 어절이 아니면 커서가 닿은 어절을 찾는다
        if let range = wordRange(client, aroundCaret: sel.location) { convert(client, range: range) }
    }

    /// 확정된 어절을 다음 가설로 바꾼다. 연타하면 계속 돈다.
    private func cycle(_ client: IMKTextInput, range: NSRange, keys: String, from: Label) {
        pendingLearn = nil
        let d = runtime.classifier.decide(keys, prev: "BR", final: true)
        let newLabel = Self.nextLabel(d, after: from)
        guard let newText = d.texts[newLabel] else { return }
        client.insertText(newText, replacementRange: range)
        lastCommit = (newText, keys, newLabel, 0)
        lastCommitAt = Date()
        deletedAfterCommit = 0
        prevLabel = newLabel
        lastTail = Self.tail(newLabel)
        runtime.learn(keys, newLabel)
        runtime.log(["event": "undo", "app": client.bundleIdentifier() ?? "", "keys": keys,
                     "from": from.rawValue, "to": newLabel.rawValue, "text": newText])
    }

    // MARK: - 확정된 글자 바꾸기 (선택 영역·커서 주변)

    private static func isWordChar(_ u: unichar) -> Bool {
        guard let s = UnicodeScalar(u) else { return false }
        let ch = Character(s)
        return isWordChar(ch) || Hangul.isHangul(ch)
    }

    /// 커서가 닿은 어절(한글·영문·`'`의 연속)의 범위
    private func wordRange(_ client: IMKTextInput, aroundCaret loc: Int) -> NSRange? {
        let docLen = client.length()
        let start = max(0, loc - Self.lookAround)
        let end = docLen == NSNotFound ? loc + Self.lookAround : min(docLen, loc + Self.lookAround)
        guard end > start,
              let around = client.attributedSubstring(from: NSRange(location: start, length: end - start))?.string else {
            return nil
        }
        let s = around as NSString
        var a = min(loc - start, s.length), b = a
        while a > 0, Self.isWordChar(s.character(at: a - 1)) { a -= 1 }
        while b < s.length, Self.isWordChar(s.character(at: b)) { b += 1 }
        guard b > a else { return nil }
        return NSRange(location: start + a, length: b - a)
    }

    /// 범위 안의 글자를 어절마다 반대 언어로 바꾼다. 한글은 키열을 되살려 영어로, 영어는 한글로 조립한다.
    private func convert(_ client: IMKTextInput, range: NSRange) {
        guard let text = client.attributedSubstring(from: range)?.string else { return }
        var out = ""
        var learned: [(keys: String, label: Label, text: String)] = []
        var run = ""
        func flush() {
            guard !run.isEmpty else { return }
            let r = convertToken(run)
            out += r.text
            if let l = r.label { learned.append((r.keys, l, r.text)) }
            run = ""
        }
        for ch in text {
            if Self.isWordChar(ch) || Hangul.isHangul(ch) { run.append(ch) } else { flush(); out.append(ch) }
        }
        flush()
        guard out != text else { return }
        client.insertText(out, replacementRange: range)
        for l in learned { runtime.learn(l.keys, l.label) }
        if learned.count == 1, let l = learned.first, out == l.text {
            // 어절 하나를 바꿨으면 연타로 다음 가설까지 돌 수 있게 기억한다
            lastCommit = (l.text, l.keys, l.label, 0)
            lastCommitAt = Date()
            deletedAfterCommit = 0
            prevLabel = l.label
            lastTail = Self.tail(l.label)
        } else {
            lastCommit = nil
        }
        runtime.log(["event": "convert", "app": client.bundleIdentifier() ?? "", "from": text, "to": out])
    }

    /// 어절 하나를 다음 가설로. 모델 가설 중 지금 글자와 같은 것이 있으면 그 다음 가설, 없으면 문자 종류별로 뒤집는다.
    private func convertToken(_ token: String) -> (text: String, keys: String, label: Label?) {
        let keys = Hangul.toKeys(token)
        let d = runtime.classifier.decide(keys, prev: "BR", final: true)
        if let current = d.texts.first(where: { $0.value == token })?.key {
            let next = Self.nextLabel(d, after: current)
            return (d.texts[next]!, keys, next)
        }
        var out = "", run = "", hangul = false
        func flush() {
            guard !run.isEmpty else { return }
            out += hangul ? Hangul.toKeys(run) : Hangul.compose(run).text
            run = ""
        }
        for ch in token {
            let h = Hangul.isHangul(ch)
            if !run.isEmpty, h != hangul { flush() }
            hangul = h
            run.append(ch)
        }
        flush()
        return (out, keys, nil)
    }
}
