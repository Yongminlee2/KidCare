import SwiftUI

/// 사용 시간 제한 화면. 정본은 안드로이드 `activity_limits.xml`·`item_app_limit.xml` — 위에서부터
/// "지금 어떤가(색 카드) → 시간 정하기 → 앱 골라 막기" 순서이고, 저장 버튼은 아래에 고정해 긴 앱 목록을 내려가지
/// 않고도 저장한다. 판단은 전부 `LimitsViewModel`.
///
/// 관리 탭 위에 전체 화면으로 띄우고 **뒤로 버튼을 직접 그린다** — 저장하지 않은 변경이 있으면 먼저 물어야 해서
/// 시스템 뒤로 버튼(가장자리 밀기 포함)을 쓰지 않는다.
struct LimitsView: View {

    @Bindable var viewModel: LimitsViewModel
    let 닫는다: () -> Void

    @State private var 버리기_확인 = false
    @State private var 전체_고르기 = false
    @State private var 고르는_앱: LimitsViewModel.AppRow?
    @State private var 고르는_시각: 밤_칸?
    @State private var 새_목록_묻기 = false
    @State private var 새_목록_이름 = ""

    private enum 밤_칸: String, Identifiable {
        case 시작, 끝
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        지금_카드
                        구역_제목("limits_time_section").padding(.top, 24)
                        시간_카드.padding(.top, 10)
                        구역_제목("limits_apps_title").padding(.top, 24)
                        Text("limits_apps_hint")
                            .font(.caption)
                            .foregroundStyle(KidCarePalette.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                        즐겨찾기_구역.padding(.top, 16)
                        한_번에_버튼.padding(.top, 8)
                        앱_목록.padding(.top, 10)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                아래_저장
            }
            .background(KidCarePalette.paper.ignoresSafeArea())
            .navigationTitle(Text("limits_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if viewModel.바뀐_것이_있다 { 버리기_확인 = true } else { 닫는다() }
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .tint(KidCarePalette.sky)
                    .accessibilityIdentifier("limits_back")
                }
            }
        }
        .task { await viewModel.읽는다() }
        .alert(String(localized: "limits_discard_title"), isPresented: $버리기_확인) {
            Button(String(localized: "limits_discard_confirm"), role: .destructive) { 닫는다() }
            Button(String(localized: "dialog_cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $전체_고르기) {
            분_목록(
                제목: String(localized: "limits_total_title"),
                선택지: LimitsViewModel.totalChoices,
                지금: viewModel.draft.totalMinutes
            ) { viewModel.draft.totalMinutes = $0 }
        }
        .sheet(item: $고르는_앱) { row in
            분_목록(
                제목: row.label,
                선택지: viewModel.선택지(row),
                지금: viewModel.지금_선택(row)
            ) {
                viewModel.앱을_고른다(row, 선택: $0)
            }
        }
        .sheet(item: $고르는_시각) { 칸 in 시각_시트(칸) }
        .alert(LimitsViewModel.새_목록_제목, isPresented: $새_목록_묻기) {
            TextField(String(localized: "limits_favorite_name"), text: $새_목록_이름)
            Button(String(localized: "limits_save")) {
                let 이름 = 새_목록_이름
                Task { await viewModel.즐겨찾기를_저장한다(이름: 이름) }
            }
            Button(String(localized: "dialog_cancel"), role: .cancel) {}
        }
    }

    // MARK: - 지금

    private var 지금_카드: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                날짜_버튼("chevron.left", 이름: "day_prev", 켜짐: !viewModel.아이폰_아이, 방향: -1)
                Text(verbatim: viewModel.날짜_제목)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(KidCarePalette.onHero)
                    .frame(maxWidth: .infinity)
                날짜_버튼("chevron.right", 이름: "day_next", 켜짐: viewModel.pastDay != nil, 방향: 1)
            }
            .padding(.bottom, 4)
            Text(verbatim: viewModel.오늘_문구)
                .font(.system(size: 27, weight: .medium))
                .foregroundStyle(KidCarePalette.onHero)
                .fixedSize(horizontal: false, vertical: true)
            if let 확인 = viewModel.확인_문구 {
                Text(verbatim: 확인)
                    .font(.caption)
                    .foregroundStyle(KidCarePalette.onHeroSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            if !viewModel.띠_조각.isEmpty {
                사용_띠(조각: viewModel.띠_조각).padding(.top, 18)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(viewModel.띠_범례) { 줄 in
                        (Text(verbatim: "● ").foregroundStyle(KidCarePalette.appColors[줄.colorIndex])
                            + Text(verbatim: 줄.text).foregroundStyle(KidCarePalette.onHero))
                            .font(.subheadline)
                    }
                }
                .padding(.top, 10)
            }
            if let 경고 = viewModel.경고_문구 {
                Text(verbatim: 경고)
                    .font(.caption)
                    .foregroundStyle(KidCarePalette.onHero)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(KidCarePalette.heroVeil, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.top, 14)
            }
            HStack(spacing: 12) {
                색_카드_버튼("limits_refresh", 바탕: KidCarePalette.heroVeil, 글자: KidCarePalette.onHero,
                         켜짐: !viewModel.아이폰_아이 && !viewModel.확인_중) {
                    await viewModel.사용_시간을_묻는다()
                }
                색_카드_버튼(viewModel.풀려_있다 ? "limits_relock" : "limits_unlock",
                         바탕: KidCarePalette.onHero, 글자: KidCarePalette.plum,
                         켜짐: viewModel.풀어줄_수_있나) {
                    await viewModel.풀어주기를_토글한다()
                }
            }
            .padding(.top, 18)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [KidCarePalette.usageStart, KidCarePalette.usageEnd],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
        .shadow(color: KidCarePalette.plum.opacity(0.25), radius: 8, y: 4)
    }

    private func 날짜_버튼(_ 그림: String, 이름: LocalizedStringKey, 켜짐: Bool, 방향: Int) -> some View {
        Button {
            Task { await viewModel.날짜를_넘긴다(방향) }
        } label: {
            Image(systemName: 그림)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(KidCarePalette.onHero)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!켜짐)
        .opacity(켜짐 ? 1 : 0.35)
        .accessibilityLabel(Text(이름))
    }

    /// 색 카드 위의 버튼. 꺼진 회색은 얼룩처럼 보여, 바탕은 두고 흐리게만 한다.
    private func 색_카드_버튼(
        _ key: LocalizedStringKey, 바탕: Color, 글자: Color, 켜짐: Bool,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        Button {
            Task { await action() }
        } label: {
            Text(key)
                .font(.system(size: 15, weight: .medium))
                .multilineTextAlignment(.center)
                .foregroundStyle(글자)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(바탕, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(KidCarePressStyle())
        .disabled(!켜짐)
        .opacity(켜짐 ? 1 : 0.45)
    }

    // MARK: - 시간 정하기

    private var 시간_카드: some View {
        VStack(alignment: .leading, spacing: 0) {
            스위치_줄("limits_total_title", 그림: "clock", 켜짐: Binding(
                get: { viewModel.draft.totalMinutes > 0 },
                set: { viewModel.전체_시간을_켠다($0) }
            ))
            Text("limits_total_hint")
                .font(.caption)
                .foregroundStyle(KidCarePalette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            if viewModel.draft.totalMinutes > 0 {
                옅은_버튼(LimitsViewModel.시간(viewModel.draft.totalMinutes)) { 전체_고르기 = true }
                    .padding(.top, 10)
            }
            Rectangle().fill(KidCarePalette.lineSoft).frame(height: 1).padding(.vertical, 12)
            스위치_줄("limits_night_title", 그림: "moon", 켜짐: Binding(
                get: { viewModel.draft.nightEnabled },
                set: { viewModel.draft.nightEnabled = $0 }
            ))
            if viewModel.draft.nightEnabled {
                HStack(spacing: 12) {
                    옅은_버튼("\(String(localized: "limits_night_start")) \(LimitsViewModel.시계(viewModel.draft.nightStartMinute))") {
                        고르는_시각 = .시작
                    }
                    옅은_버튼("\(String(localized: "limits_night_end")) \(LimitsViewModel.시계(viewModel.draft.nightEndMinute))") {
                        고르는_시각 = .끝
                    }
                }
                .padding(.top, 10)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .kidCareCard()
    }

    private func 스위치_줄(_ key: LocalizedStringKey, 그림: String, 켜짐: Binding<Bool>) -> some View {
        Toggle(isOn: 켜짐) {
            HStack(spacing: 12) {
                Image(systemName: 그림)
                    .font(.system(size: 20))
                    .foregroundStyle(KidCarePalette.sky)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(key).font(.system(size: 15, weight: .medium)).foregroundStyle(KidCarePalette.ink)
            }
        }
        .tint(KidCarePalette.sky)
        .frame(minHeight: 48)
        .disabled(!viewModel.편집할_수_있나)
    }

    private func 옅은_버튼(_ 글: String, _ 누르면: @escaping () -> Void) -> some View {
        Button(action: 누르면) { Text(verbatim: 글) }
            .buttonStyle(KidCareTonalButtonStyle(fullWidth: true))
            .disabled(!viewModel.편집할_수_있나)
    }

    // MARK: - 즐겨찾기·한 번에 막기

    private var 즐겨찾기_구역: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("limits_favorites")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(KidCarePalette.ink)
            Text("limits_favorite_hint")
                .font(.caption)
                .foregroundStyle(KidCarePalette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
            if viewModel.편집할_수_있나 {
                줄바꿈_배치(간격: 8) {
                    ForEach(viewModel.즐겨찾기) { 목록 in
                        // 누르면 그 목록대로. 직접 만든 목록은 길게 눌러 바꾸거나 지운다.
                        Button { Task { await viewModel.즐겨찾기를_건다(목록.doc) } } label: {
                            칩(목록.title, 바탕: 목록.active ? KidCarePalette.berrySoft : KidCarePalette.paperCard)
                        }
                        .buttonStyle(KidCarePressStyle())
                        .contextMenu {
                            if !목록.builtin {
                                Button(String(localized: "limits_favorite_update"), systemImage: "arrow.triangle.2.circlepath") {
                                    Task { await viewModel.즐겨찾기를_바꾼다(목록.doc) }
                                }
                                Button(String(localized: "limits_favorite_delete"), systemImage: "trash", role: .destructive) {
                                    Task { await viewModel.즐겨찾기를_지운다(목록.doc) }
                                }
                            }
                        }
                        .accessibilityAddTraits(목록.active ? .isSelected : [])
                    }
                    Button {
                        if viewModel.목록을_만들_수_있나() {
                            새_목록_이름 = ""
                            새_목록_묻기 = true
                        }
                    } label: {
                        칩(String(localized: "limits_favorite_save"), 바탕: KidCarePalette.skySoft)
                    }
                    .buttonStyle(KidCarePressStyle())
                }
                .padding(.top, 4)
            }
        }
    }

    private func 칩(_ 글: String, 바탕: Color) -> some View {
        Text(verbatim: 글)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(KidCarePalette.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 36)
            .background(바탕, in: Capsule())
            .overlay(Capsule().strokeBorder(KidCarePalette.lineSoft, lineWidth: 1))
            .padding(.vertical, 4)
            .contentShape(Rectangle())
    }

    private var 한_번에_버튼: some View {
        HStack(spacing: 12) {
            Button { Task { await viewModel.모두_막는다() } } label: {
                Text("limits_block_all")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(KidCarePalette.onHero)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(KidCarePalette.rose, in: Capsule())
            }
            .buttonStyle(KidCarePressStyle())
            .disabled(!viewModel.편집할_수_있나 || viewModel.저장_중)
            .opacity(viewModel.편집할_수_있나 && !viewModel.저장_중 ? 1 : 0.45)
            Button { Task { await viewModel.모두_푼다() } } label: { Text("limits_unblock_all") }
                .buttonStyle(KidCareTonalButtonStyle(minHeight: 54, fullWidth: true))
                .disabled(!viewModel.풀_것이_있나 || viewModel.저장_중)
        }
    }

    // MARK: - 앱

    @ViewBuilder
    private var 앱_목록: some View {
        let 줄들 = viewModel.앱_줄
        if !줄들.isEmpty {
            LazyVStack(spacing: 0) {
                ForEach(줄들) { row in
                    if row.id != 줄들.first?.id {
                        Rectangle().fill(KidCarePalette.lineSoft).frame(height: 1).padding(.horizontal, 16)
                    }
                    앱_줄_보기(row)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .kidCareCard()
        }
    }

    private func 앱_줄_보기(_ row: LimitsViewModel.AppRow) -> some View {
        let 색 = KidCarePalette.appColors[LimitsViewModel.앱_색_번호(row.packageName)]
        return HStack(spacing: 14) {
            Button { 고르는_앱 = row } label: {
                HStack(spacing: 14) {
                    앱_그림(row, 색: 색)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: row.label)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(KidCarePalette.ink)
                            .lineLimit(1)
                        Text(verbatim: row.detail)
                            .font(.caption)
                            .foregroundStyle(KidCarePalette.inkSoft)
                            .multilineTextAlignment(.leading)
                        if let 비율 = row.barFraction {
                            막대(비율, 색: 색).padding(.top, 6)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // `.disabled` 는 줄 전체를 흐리게 한다. 안드로이드는 눌리지만 않게 한다.
            .allowsHitTesting(!row.fixed)
            .accessibilityRemoveTraits(row.fixed ? .isButton : [])
            VStack(spacing: 2) {
                Text("limits_block_app")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(KidCarePalette.inkSoft)
                Toggle(isOn: Binding(
                    get: { row.blocked },
                    set: { viewModel.앱_시간을_정한다(row, 분: $0 ? 0 : nil) }
                )) {
                    Text(verbatim: "\(row.label) \(String(localized: "limits_block_app"))")
                }
                .labelsHidden()
                .tint(KidCarePalette.rose)
            }
            // 막을 수 없는 앱은 스위치 자리만 비워 둔다.
            .opacity(row.fixed ? 0 : 1)
            .disabled(row.fixed)
            .accessibilityHidden(row.fixed)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(row.blocked ? KidCarePalette.berrySoft : KidCarePalette.paperCard)
    }

    /// 아이 폰의 실제 아이콘. 아직 못 받은 앱은 첫 글자를 보인다.
    @ViewBuilder
    private func 앱_그림(_ row: LimitsViewModel.AppRow, 색: Color) -> some View {
        if let data = viewModel.아이콘[row.packageName], let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        } else {
            Text(verbatim: String(row.label.prefix(1)).uppercased())
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(KidCarePalette.onHero)
                .frame(width: 44, height: 44)
                .background(색, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityHidden(true)
        }
    }

    private func 막대(_ 비율: Double, 색: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(KidCarePalette.lineSoft)
                Capsule().fill(색).frame(width: geo.size.width * 비율)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    // MARK: - 아래

    private var 아래_저장: some View {
        VStack(spacing: 0) {
            Rectangle().fill(KidCarePalette.lineSoft).frame(height: 1)
            VStack(spacing: 8) {
                if let 상태 = viewModel.상태_문구 {
                    Text(verbatim: 상태)
                        .font(.subheadline)
                        .foregroundStyle(KidCarePalette.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
                Button { Task { await viewModel.저장한다() } } label: {
                    Text("limits_save")
                }
                .buttonStyle(KidCareFilledButtonStyle(minHeight: 56))
                .disabled(!viewModel.저장할_수_있나)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    private func 구역_제목(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(KidCarePalette.ink)
    }

    private func 시각_시트(_ 칸: 밤_칸) -> some View {
        VStack(spacing: 8) {
            (칸 == .시작 ? Text("limits_night_start") : Text("limits_night_end"))
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(KidCarePalette.ink)
            DatePicker("", selection: Binding(
                get: {
                    ControlInput.date(minuteOfDay: 칸 == .시작 ? viewModel.draft.nightStartMinute : viewModel.draft.nightEndMinute)
                },
                set: { date in
                    let minute = ControlInput.minuteOfDay(date)
                    if 칸 == .시작 { viewModel.draft.nightStartMinute = minute } else { viewModel.draft.nightEndMinute = minute }
                }
            ), displayedComponents: .hourAndMinute)
            .datePickerStyle(.wheel)
            .labelsHidden()
            // 24시간 바퀴 — 안드로이드 `TimeFormat.CLOCK_24H`.
            .environment(\.locale, Locale(identifier: "en_GB"))
        }
        .padding(.top, 24)
        .presentationDetents([.height(300)])
        .presentationDragIndicator(.visible)
    }
}

/// 오늘 시간이 어느 앱에 갔는지 한 줄로. 처음 값이 들어올 때 왼쪽에서 자란다.
private struct 사용_띠: View {
    let 조각: [LimitsViewModel.Segment]

    @State private var 자람 = false

    var body: some View {
        GeometryReader { geo in
            let 합 = max(조각.reduce(0) { $0 + $1.minutes }, 1)
            let 틈: CGFloat = 2
            let 폭 = max(geo.size.width - 틈 * CGFloat(조각.count), 0)
            HStack(spacing: 틈) {
                ForEach(조각) { piece in
                    Rectangle()
                        .fill(piece.colorIndex.map { KidCarePalette.appColors[$0] } ?? KidCarePalette.onHeroSoft)
                        .frame(width: 폭 * CGFloat(piece.minutes) / CGFloat(합))
                }
            }
            .scaleEffect(x: 자람 ? 1 : 0, anchor: .leading)
        }
        .frame(height: 18)
        .background(KidCarePalette.heroVeil)
        .clipShape(Capsule())
        .onAppear { withAnimation(.easeOut(duration: 0.7)) { 자람 = true } }
        .accessibilityHidden(true)
    }
}

/// 하나만 고르는 목록(안드로이드 `setSingleChoiceItems` 대화상자). 고르면 곧바로 닫힌다.
private struct 분_목록: View {
    let 제목: String
    let 선택지: [Int]
    let 지금: Int
    let 골랐다: (Int) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(선택지, id: \.self) { 분 in
                Button {
                    골랐다(분)
                    dismiss()
                } label: {
                    HStack {
                        Text(verbatim: 이름(분))
                            .foregroundStyle(KidCarePalette.ink)
                        Spacer()
                        if 분 == 지금 { Image(systemName: "checkmark").foregroundStyle(KidCarePalette.sky) }
                    }
                }
            }
            .navigationTitle(Text(verbatim: 제목))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "dialog_cancel")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func 이름(_ 분: Int) -> String {
        switch 분 {
        case LimitsViewModel.noLimit: return String(localized: "limits_normal_choice")
        case LimitsViewModel.always: return String(localized: "limits_always_choice")
        case 0: return String(localized: "limits_block_choice")
        default: return LimitsViewModel.시간(분)
        }
    }
}
