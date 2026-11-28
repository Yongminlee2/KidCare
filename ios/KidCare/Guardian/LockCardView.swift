import SwiftUI

/// 관리 탭 맨 위의 전체 잠금 카드. 정본은 안드로이드 `view_lock_card.xml` — **카드 색이 곧 상태다**(풀려 있으면
/// 낮, 잠기면 밤). 판단은 전부 `LockCardViewModel`.
struct LockCardView: View {

    let viewModel: LockCardViewModel

    var body: some View {
        let 잠김 = viewModel.잠겨_있나
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                마스코트(잠김)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: viewModel.제목)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(KidCarePalette.onHero)
                    Text(verbatim: viewModel.설명)
                        .font(.system(size: 13))
                        .foregroundStyle(KidCarePalette.onHeroSoft)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                Task { await viewModel.누른다() }
            } label: {
                Label {
                    Text(verbatim: viewModel.버튼_글)
                } icon: {
                    Image(systemName: 잠김 ? "lock.open.fill" : "lock.fill")
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(잠김 ? KidCarePalette.plum : KidCarePalette.rose)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(KidCarePalette.onHero, in: Capsule())
            }
            .buttonStyle(KidCarePressStyle())
            .disabled(!viewModel.누를_수_있나)
            // 꺼진 회색 바탕은 색 카드 위에서 얼룩처럼 보인다 — 흰 바탕을 둔 채 흐리게만 한다.
            .opacity(viewModel.누를_수_있나 ? 1 : 0.6)
            .accessibilityIdentifier("lock_button")
            .padding(.top, 14)
            if let 상태 = viewModel.상태_문구 {
                Text(verbatim: 상태)
                    .font(.system(size: 13))
                    .foregroundStyle(KidCarePalette.onHero)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
            }
        }
        .padding(18)
        .background {
            ZStack {
                LinearGradient(colors: [KidCarePalette.dayStart, KidCarePalette.dayEnd],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                LinearGradient(colors: [KidCarePalette.nightStart, KidCarePalette.nightEnd],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .opacity(잠김 ? 1 : 0)
            }
            .animation(.easeInOut(duration: 0.5), value: 잠김)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: KidCarePalette.plum.opacity(0.25), radius: 8, y: 4)
    }

    private func 마스코트(_ 잠김: Bool) -> some View {
        ZStack {
            // 아이 폰의 대답을 기다리는 동안 마스코트 뒤의 동그라미가 숨 쉰다.
            if viewModel.바쁨 {
                Circle().fill(KidCarePalette.heroVeil)
                    .phaseAnimator([false, true]) { 원, 부풂 in
                        원.scaleEffect(부풂 ? 1.18 : 1).opacity(부풂 ? 0.35 : 1)
                    } animation: { _ in .easeInOut(duration: 0.7) }
            } else {
                Circle().fill(KidCarePalette.heroVeil)
            }
            // 상태가 바뀌는 순간에만 통통 튄다.
            Image("Mascot3D")
                .resizable()
                .scaledToFit()
                .frame(width: 62, height: 62)
                .keyframeAnimator(initialValue: 1.0, trigger: 잠김) { 그림, 크기 in
                    그림.scaleEffect(크기)
                } keyframes: { _ in
                    MoveKeyframe(0.8)
                    SpringKeyframe(1.0, duration: 0.5, spring: .bouncy(extraBounce: 0.2))
                }
        }
        .frame(width: 76, height: 76)
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: 잠김 ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(잠김 ? KidCarePalette.plum : KidCarePalette.dayStart)
                .frame(width: 30, height: 30)
                .background(KidCarePalette.onHero, in: Circle())
        }
        .accessibilityHidden(true)
    }
}

/// 사용 시간·앱 막기 화면으로 들어가는 문(xml `limits_button`).
struct LimitsEntryCard: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                KidCareSticker(systemImage: "clock.fill", background: KidCarePalette.appOrange)
                Text("limits_open_button")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(KidCarePalette.ink)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(KidCarePalette.inkSoft)
            }
            .frame(minHeight: 40)
            .padding(14)
            .kidCareCard()
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(KidCarePressStyle())
        .accessibilityIdentifier("limits_open_button")
    }
}
