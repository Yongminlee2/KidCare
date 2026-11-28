import SwiftUI

/// 관리 탭 화면. 정본은 안드로이드 `fragment_control.xml` — 카드 순서(전체 잠금 → 앱·사용 시간 → 인터넷 →
/// 소리 → 폰찾기 → 한마디 → 알람 → 상태 줄)와 색·치수를 그대로 옮긴다. 판단은 전부 `ControlViewModel` 과
/// `LockCardViewModel`.
///
/// 소리 모드 버튼 셋을 채운 색이 아니라 옅은 색으로 둔 이유(xml :6-9): 셋 다 진하면 "지금
/// 눌러야 할 것"이 셋으로 보이는데, 이 화면에서 진짜 강한 동작은 핸드폰 찾기 하나뿐이다.
struct ControlView: View {

    let viewModel: ControlViewModel
    /// 맨 위 전체 잠금 카드. 주인은 `GuardianRootView` 다. 관리 탭만 그려 보는 테스트에서는 없다.
    var 잠금: LockCardViewModel? = nil

    /// 칩 모서리 `ShapeAppearance.KidCare.Small`(themes.xml:82-85).
    private let 칩_모서리: CGFloat = 12
    /// 소리 모드 버튼 모서리(xml `app:cornerRadius="24dp"`).
    private let 모드_모서리: CGFloat = 24

    /// 열려 있는 사용 시간 제한 화면. 열 때마다 새로 만든다(안드로이드 `LimitsActivity` 처럼 들어올 때 새로 읽는다).
    @State private var 사용_시간: LimitsViewModel?

    /// 칩은 입력칸을 채우기만 한다 — 잘못 누른 한 줄은 아이 폰에 이미 떠서 되돌릴 수 없다(xml :300-303).
    private let 칩_문구: [String.LocalizationValue] = [
        "control_message_chip_where", "control_message_chip_call",
        "control_message_chip_come_home", "control_message_chip_meal",
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let 안내 = viewModel.아이_안내 {
                    Text(안내)
                        .font(.subheadline)
                        .foregroundStyle(KidCarePalette.inkSoft)
                        .padding(.bottom, 2)
                }

                // `아이_안내` 를 재사용하지 않는다 — 그것은 오류 문구 자리라 구독이 지우고 덮는다.
                // 이 줄은 아이폰 아이를 고른 동안 **늘** 있어야 한다(판정 기록 6·7).
                if viewModel.아이폰이라_못_한다고_말할까 {
                    Text("ios_child_no_remote_control")
                        .font(.subheadline)
                        .foregroundStyle(KidCarePalette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 2)
                }

                if let 잠금 {
                    LockCardView(viewModel: 잠금)
                        .padding(.bottom, 2)
                }

                // 사용 시간 제한은 설정할 것이 많아 따로 화면을 연다. 아이폰 아이에게도 문은 열어 둔다 — 들어가면
                // "아이폰에는 걸 수 없어요"를 그 화면이 말한다(안드로이드와 같다).
                LimitsEntryCard { 사용_시간 = viewModel.사용_시간_화면() }
                    .disabled(viewModel.childUid == nil)

                인터넷_카드
                소리_카드
                폰찾기_카드
                한마디_카드
                알람_카드

                명령_상태_줄
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 28)
        }
        // 스크롤한 글이 상태 표시줄(시계) 밑으로 비쳐 겹치지 않게 제 영역에서 자른다 — 안드로이드는
        // 상태 표시줄을 바탕색으로 칠해 같은 겹침이 없다. 바탕색은 잘린 뒤에 깔아 위쪽 안전 영역까지 채운다.
        .clipped()
        .background(KidCarePalette.paper)
        .scrollDismissesKeyboard(.interactively)
        .fullScreenCover(item: $사용_시간) { 화면 in
            LimitsView(viewModel: 화면) {
                화면.정리한다()
                사용_시간 = nil
            }
        }
    }

    // MARK: - 카드

    /// 보기만 한다 — 끄고 켜기는 안드로이드가 다른 앱에 허용하지 않는다는 사실을 카드 안에 적는다(xml).
    private var 인터넷_카드: some View {
        카드 {
            HStack(alignment: .top, spacing: 14) {
                KidCareSticker(systemImage: viewModel.인터넷_아이콘,
                               background: KidCarePalette.skySoft, tint: KidCarePalette.sky)
                VStack(alignment: .leading, spacing: 2) {
                    카드_제목("control_section_network")
                    Text(viewModel.인터넷_문구).font(.subheadline).foregroundStyle(KidCarePalette.ink)
                    if let 스위치 = viewModel.와이파이_스위치_문구 {
                        Text(스위치).font(.caption).foregroundStyle(KidCarePalette.inkSoft)
                    }
                    // 아이폰 아이에게는 "안드로이드가 허용하지 않아요"가 틀린 문장이다(통합 검토 L3).
                    // 카드는 그대로 둔다 — 아이폰도 `network` 를 실제로 올린다.
                    Text(String(localized: viewModel.인터넷_설명_키))
                        .font(.caption)
                        .foregroundStyle(KidCarePalette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var 소리_카드: some View {
        // 아이폰 아이는 `ringerMode` 를 일부러 빈 값으로 쓴다(`Documents.swift`). 그래서 상태 줄은 영원히
        // "확인되지 않음"이고 '새로 확인'은 눌러도 영원히 안 바뀐다. 값이 없는 칸과 답이 없는 질문을 흐리게
        // 남겨 두느니 지운다(판정 기록 7). 여기서만 플랫폼을 직접 비교하는 이유는 질문이 다르기 때문이다 —
        // "명령을 보낼 수 있나"가 아니라 "보여줄 값이 있나"다.
        let 상태를_보인다 = viewModel.플랫폼 != .iOS
        return 카드 {
            HStack(spacing: 14) {
                KidCareSticker(systemImage: 상태를_보인다 ? viewModel.소리_상태_아이콘 : "speaker.wave.2.fill",
                               background: KidCarePalette.grassSoft, tint: KidCarePalette.grass)
                VStack(alignment: .leading, spacing: 2) {
                    카드_제목("control_section_ringer")
                    if 상태를_보인다 {
                        Text(viewModel.소리_상태_문구)
                            .font(.subheadline)
                            .foregroundStyle(KidCarePalette.ink)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if 상태를_보인다 {
                    Button {
                        Task { await viewModel.소리_상태를_묻는다() }
                    } label: {
                        Label("control_ringer_refresh", systemImage: "arrow.clockwise").font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(KidCarePalette.sky)
                    .frame(minHeight: 40)
                    .disabled(!viewModel.새로_확인_활성화)
                    .opacity(viewModel.새로_확인_활성화 ? 1 : 0.38)
                }
            }
            if 상태를_보인다, viewModel.방해금지_안내를_보이는가 {
                보조_문구("control_ringer_dnd_note").padding(.top, 6)
            }
            모드_버튼들.padding(.top, 14)

            // 아이 폰이 `lockEnabled` 를 **읽지 않으므로** 아이폰 아이에게는 줄째 지운다 —
            // 소리 상태 줄과 같은 이유다(통합 검토 M1). 보내는 자리에도 guard 가 따로 있다.
            if viewModel.잠금_스위치를_보일까 {
                Rectangle().fill(KidCarePalette.lineSoft).frame(height: 1).padding(.vertical, 14)
                // 사람이 민 값만 저장으로 간다 — 서버에서 온 값은 get 으로만 들어온다(:234-238).
                Toggle(isOn: Binding(
                    get: { viewModel.lockEnabled },
                    set: { 값 in Task { await viewModel.잠금을_바꾼다(값) } }
                )) {
                    Text("control_lock_switch")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(KidCarePalette.ink)
                }
                .tint(KidCarePalette.sky)
                .frame(minHeight: 48)
                // 아이가 없으면 저장할 곳이 없다. 뷰모델이 값을 안 바꾸는 setter 라 스위치가 켜진
                // 모양으로 남을 수 있어 아예 막는다(통합 검토 M2, 다른 보내는 버튼들과 같다).
                .disabled(!viewModel.버튼_활성화)
                .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
                보조_문구("control_lock_hint")
            }
        }
    }

    private var 모드_버튼들: some View {
        HStack(spacing: 12) {
            모드_버튼(RingerMode.normal, 문구: "control_mode_normal", 그림: "speaker.wave.2.fill")
            모드_버튼(RingerMode.vibrate, 문구: "control_mode_vibrate", 그림: "iphone.radiowaves.left.and.right")
            모드_버튼(RingerMode.silent, 문구: "control_mode_silent", 그림: "speaker.slash.fill")
        }
    }

    /// 그림을 위, 이름을 아래 두 줄로 — 셋으로 갈린 폭에서 큰 글꼴이면 한 줄은 말줄임으로 잘린다(xml).
    /// 선택된 모드만 채운 색이다(renderRingerState — sky/on_accent, 나머지 sky_soft/sky).
    private func 모드_버튼(_ mode: String, 문구: LocalizedStringKey, 그림: String) -> some View {
        let 선택됨 = viewModel.선택된_모드인가(mode)
        return Button {
            Task { await viewModel.소리_모드를_보낸다(mode) }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: 그림).font(.system(size: 22))
                Text(문구).font(.subheadline.weight(.medium))
            }
            .foregroundStyle(선택됨 ? KidCarePalette.onAccent : KidCarePalette.sky)
            .frame(maxWidth: .infinity, minHeight: 66)
            .background(선택됨 ? KidCarePalette.sky : KidCarePalette.skySoft, in: RoundedRectangle(cornerRadius: 모드_모서리, style: .continuous))
        }
        .buttonStyle(KidCarePressStyle())
        .disabled(!viewModel.버튼_활성화)
        .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
    }

    private var 폰찾기_카드: some View {
        let 울리는_중 = viewModel.울리는_중이라고_믿는가
        return 카드 {
            Button {
                Task { await viewModel.폰찾기_버튼을_눌렀다() }
            } label: {
                Label(울리는_중 ? "control_find_stop" : "control_find_phone", systemImage: "bell.and.waves.left.and.right")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(KidCarePalette.onBerry)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(KidCarePalette.berry, in: Capsule())
            }
            .buttonStyle(KidCarePressStyle())
            .disabled(!viewModel.버튼_활성화)
            .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
            보조_문구("control_find_hint").padding(.top, 8)
            // 앱을 새로 열면 아이 폰이 울리는지 알 방법이 없다 — 언제든 끌 길을 열어 둔다.
            // 우리가 방금 울렸으면 큰 버튼이 같은 일을 하므로 숨긴다(:886-887).
            if !울리는_중 {
                글자_버튼("control_find_stop_hint") { await viewModel.소리를_끈다() }
                    .padding(.top, 4)
            }
        }
    }

    private var 한마디_카드: some View {
        @Bindable var vm = viewModel
        return 카드 {
            카드_머리("control_section_message", 그림: "paperplane.fill", 바탕: KidCarePalette.appViolet)
            줄바꿈_배치(간격: 8) {
                ForEach(칩_문구.indices, id: \.self) { i in
                    Button {
                        vm.메시지 = String(localized: 칩_문구[i])
                    } label: {
                        // M3 `Chip.Suggestion`: 높이 32, 모서리 shapeAppearanceCornerSmall(= KidCare.Small 12),
                        // 선 1 colorOutline(line), 글자 LabelLarge 15 medium colorOnSurfaceVariant(ink_soft).
                        // 누르는 자리는 48 이다 — 그만큼 위아래로 비워 줄 간격도 안드로이드와 같아진다.
                        Text(String(localized: 칩_문구[i]))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(KidCarePalette.inkSoft)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 32)
                            .overlay(
                                RoundedRectangle(cornerRadius: 칩_모서리, style: .continuous)
                                    .strokeBorder(KidCarePalette.line, lineWidth: 1)
                            )
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KidCarePressStyle())
                    // 보내기만 끄고 칩을 열어 두면 부모가 문장을 골라 놓고 못 보낸다(판정 기록 7).
                    .disabled(!viewModel.버튼_활성화)
                    .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
                }
            }
            .padding(.top, 14)
            // `Widget.KidCare.TextField` + counterEnabled — 100자에서 입력이 멈출 때 왜 멈췄는지 보인다.
            KidCareOutlinedField(
                label: "control_message_hint",
                text: $vm.메시지,
                lines: 1...3,
                maxLength: ControlViewModel.messageMaxLength,
                showsCounter: true,
                surface: KidCarePalette.paperCard
            )
            // 쓸 수 없는 편지를 쓰게 하지 않는다(판정 기록 7).
            .disabled(!viewModel.버튼_활성화)
            .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
            .padding(.top, 8)
            채운_버튼("control_message_send", 그림: "paperplane.fill") {
                await viewModel.메시지를_보낸다()
            }
            .padding(.top, 8)
            보조_문구("control_message_hint_detail").padding(.top, 8)
        }
    }

    private var 알람_카드: some View {
        @Bindable var vm = viewModel
        return 카드 {
            카드_머리("control_section_alarm", 그림: "alarm.fill", 바탕: KidCarePalette.appOrange)
            if let 알람 = viewModel.알람_상태_문구 {
                Text(알람)
                    .font(.subheadline)
                    .foregroundStyle(KidCarePalette.inkSoft)
                    .padding(.top, 20)
            }
            알람_시각_줄
                .disabled(!viewModel.버튼_활성화)
                .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
                .padding(.top, 12)
            // 20자면 아이 폰 알림 제목 한 줄이다(xml).
            KidCareOutlinedField(
                label: "control_alarm_label_hint",
                text: $vm.알람_이름,
                maxLength: ControlViewModel.alarmLabelMaxLength,
                surface: KidCarePalette.paperCard
            )
            .disabled(!viewModel.버튼_활성화)
            .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
            .padding(.top, 8)
            채운_버튼("control_alarm_set", 그림: "alarm") {
                await viewModel.알람을_맞춘다()
            }
            .padding(.top, 8)
            // 폰찾기의 '이미 울리고 있다면'과 같은 이유로 늘 살아 있다(xml).
            글자_버튼("control_alarm_cancel") { await viewModel.알람을_끈다() }
                .padding(.top, 4)
            보조_문구("control_alarm_hint_detail").padding(.top, 8)
        }
    }

    /// 안드로이드는 알약 버튼(`alarm_time_button`)을 눌러 24시간 고정 시각 창을 띄운다. 여기서는 시스템 시각
    /// 고르기를 그 자리에 둔다(계획서 판정 기록 6). 로캘 `en_GB`(24시간, "07:30")는 **고르기에만** 건다 — 줄
    /// 전체에 걸면 라벨 문구까지 그 로캘의 번역을 찾는다. 숫자로 입력하게 하지 않는 이유는 0~1439 밖 값이 생길
    /// 수 있어서다.
    private var 알람_시각_줄: some View {
        HStack(spacing: 8) {
            Label("control_alarm_picker_title", systemImage: "alarm")
                .font(.headline)
                .foregroundStyle(KidCarePalette.sky)
            Spacer(minLength: 8)
            DatePicker(
                "",
                selection: Binding(
                    get: { ControlInput.date(minuteOfDay: viewModel.alarmMinute) },
                    set: { viewModel.alarmMinute = ControlInput.minuteOfDay($0) }
                ),
                displayedComponents: .hourAndMinute
            )
            .labelsHidden()
            .environment(\.locale, Locale(identifier: "en_GB"))
        }
        .frame(minHeight: 64)
        .padding(.horizontal, 20)
        .background(KidCarePalette.skySoft, in: Capsule())
    }

    /// 명령 상태 한 줄(xml). 스피너는 `sending` 에서만 돈다.
    private var 명령_상태_줄: some View {
        HStack(spacing: 10) {
            if viewModel.commandUi.isSpinning {
                ProgressView().controlSize(.small)
            }
            if let 문구 = viewModel.commandUi.text {
                Text(문구).font(.subheadline).foregroundStyle(KidCarePalette.ink)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - 조각

    /// 안쪽 여백 18 의 카드(xml `MaterialCardView` + `padding="18dp"`).
    private func 카드<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kidCareCard()
    }

    private func 카드_머리(_ key: LocalizedStringKey, 그림: String, 바탕: Color) -> some View {
        HStack(spacing: 14) {
            KidCareSticker(systemImage: 그림, background: 바탕)
            카드_제목(key)
            Spacer(minLength: 0)
        }
    }

    /// 카드 제목 — TitleMedium 18 medium `ink`.
    private func 카드_제목(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(KidCarePalette.ink)
    }

    private func 보조_문구(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.caption)
            .foregroundStyle(KidCarePalette.inkSoft)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// `Widget.KidCare.Button` 높이 52.
    private func 채운_버튼(_ key: LocalizedStringKey, 그림: String, action: @escaping @MainActor () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Label(key, systemImage: 그림)
        }
        .buttonStyle(KidCareFilledButtonStyle(minHeight: 52))
        .disabled(!viewModel.버튼_활성화)
    }

    /// `Widget.KidCare.Button.Text`.
    private func 글자_버튼(_ key: LocalizedStringKey, action: @escaping @MainActor () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Text(key)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(KidCarePalette.sky)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.버튼_활성화)
        .opacity(viewModel.버튼_활성화 ? 1 : 0.38)
    }
}

/// 칩을 폭에 맞춰 줄바꿈한다 — 안드로이드 `ChipGroup` 기본 간격 8dp. 사용 시간 화면의 즐겨찾기도 쓴다.
struct 줄바꿈_배치: Layout {
    var 간격: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let 너비 = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, 줄높이: CGFloat = 0, 최대너비: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > 너비 {
                x = 0
                y += 줄높이 + 간격
                줄높이 = 0
            }
            x += size.width + 간격
            줄높이 = max(줄높이, size.height)
            최대너비 = max(최대너비, x - 간격)
        }
        return CGSize(width: 최대너비, height: y + 줄높이)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, 줄높이: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += 줄높이 + 간격
                줄높이 = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + 간격
            줄높이 = max(줄높이, size.height)
        }
    }
}

/// 관리 탭 화면의 순수 도우미.
enum ControlInput {

    /// 안드로이드 `android:maxLength` — 넘치는 글자는 들어오는 즉시 자른다.
    static func clamp(_ text: String, max: Int) -> String {
        String(text.prefix(max))
    }

    /// 하루 안의 분을 `DatePicker` 가 다룰 날짜로. 날짜 부분은 의미가 없다 — 명령에는 분만 간다.
    /// 2001-01-01 을 쓰는 이유: 어느 시간대에서도 서머타임 전환일이 아니라 시·분이 그대로 돌아온다.
    static func date(minuteOfDay: Int, calendar: Calendar = .current) -> Date {
        let components = DateComponents(year: 2001, month: 1, day: 1, hour: minuteOfDay / 60, minute: minuteOfDay % 60)
        return calendar.date(from: components) ?? Date(timeIntervalSinceReferenceDate: 0)
    }

    static func minuteOfDay(_ date: Date, calendar: Calendar = .current) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
}
