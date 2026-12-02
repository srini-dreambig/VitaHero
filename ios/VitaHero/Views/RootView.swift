import SwiftUI

/// Restoring, signed out, or signed in: the three places the app can open to.
struct RootView: View {
    @EnvironmentObject private var auth: AuthManager
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var l10n: L10n
    @StateObject private var clinician = ClinicianStore()
    @StateObject private var dietician = DieticianStore()

    /// Screeners and physicians work camps, not a family's records. The role
    /// is the server's; the screens they open ask it again for every action.
    private var isClinician: Bool {
        let role = auth.profile?.role.uppercased() ?? ""
        return role == "PHYSICIAN" || role == "SCREENER"
    }

    /// A dietician reads growth and haemoglobin across their schools and
    /// writes plans; they have no family of their own to load.
    private var isDietician: Bool {
        auth.profile?.role.uppercased() == "DIETICIAN"
    }

    var body: some View {
        Group {
            switch auth.phase {
            case .restoring:
                SplashView()
            case .signedOut:
                if l10n.hasChosen { SignInView() } else { LanguagePickerView(firstRun: true) }
            case .signedIn:
                if isClinician {
                    ClinicianHomeView().environmentObject(clinician)
                } else if isDietician {
                    DieticianHomeView().environmentObject(dietician)
                } else {
                    MainTabView()
                }
            }
        }
        .task {
            if auth.phase == .restoring { await auth.restore() }
            #if DEBUG
            await screenshotSignIn()
            #endif
        }
        .onChange(of: auth.phase) { phase in
            switch phase {
            case .signedIn:
                Task {
                    await syncLanguage()
                    if !isClinician && !isDietician { await store.loadAll(profile: auth.profile) }
                }
            case .signedOut:
                store.reset()
                clinician.reset()
                dietician.reset()
            case .restoring:
                break
            }
        }
    }

    #if DEBUG
    /// CI's screenshot run: English, then the Firebase test number's sign-in.
    private func screenshotSignIn() async {
        guard let phone = ScreenshotMode.phone, let code = ScreenshotMode.code else { return }
        if !l10n.hasChosen { l10n.set(.en) }
        guard auth.phase == .signedOut else { return }
        do {
            try await auth.sendCode(to: phone)
            try await auth.verify(code: code)
        } catch {
            // NSLog reaches the simulator's log, where CI reads it; quitting
            // makes CI stop instead of photographing the sign-in screen.
            var ns = error as NSError
            if case .firebase(let underlying, _) = error as? SignInError { ns = underlying as NSError }
            NSLog("VH_SHOT sign-in failed: %@ %ld %@ | %@", ns.domain, ns.code, ns.userInfo.description,
                  error.localizedDescription)
            exit(EXIT_FAILURE)
        }
    }
    #endif

    /// The language the parent chose on this phone is the one the server
    /// keeps, so notifications reach them in it.
    private func syncLanguage() async {
        guard let profile = auth.profile, profile.localeCode != l10n.language.rawValue else { return }
        try? await auth.save { $0.localeCode = l10n.language.rawValue }
    }
}

struct SplashView: View {
    var body: some View {
        VStack(spacing: 16) {
            BrandLogo(height: 96)
            ProgressView()
        }
    }
}

/// The first screen on a new phone, and the language row in Profile.
struct LanguagePickerView: View {
    var firstRun = false
    @EnvironmentObject private var l10n: L10n
    @EnvironmentObject private var auth: AuthManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if firstRun {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        BrandLogo(height: 64)
                        Text(L("app_subtitle")).foregroundColor(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            }
            Section(L("language")) {
                ForEach(AppLanguage.allCases) { language in
                    Button {
                        choose(language)
                    } label: {
                        HStack {
                            Text(language.nativeName).foregroundColor(.primary)
                            Spacer()
                            if language == l10n.language && l10n.hasChosen {
                                Image(systemName: "checkmark").foregroundColor(Brand.orange)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(firstRun ? "" : L("language"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choose(_ language: AppLanguage) {
        l10n.set(language)
        guard !firstRun else { return }
        Task { try? await auth.save { $0.localeCode = language.rawValue } }
        dismiss()
    }
}

/// Phone number, then the SMS code.
struct SignInView: View {
    @EnvironmentObject private var auth: AuthManager
    @State private var phone = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var busy = false
    @State private var error: String?
    @State private var resendIn = 0
    @State private var timer: Timer?

    private var digits: String { phone.filter(\.isNumber) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    BrandLogo(height: 56)
                    if !codeSent {
                        Illustration(scene: .growth)
                            .frame(maxWidth: .infinity)
                            .frame(height: 180)
                            .background(Brand.beige)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .padding(.vertical, 8)
                    }
                    Text(codeSent ? L("otp_title") : L("verify_number")).font(.vh(.largeTitle, .bold))
                    Text(codeSent ? "\(L("otp_subtitle")) \(AppConfig.countryCode) \(digits)" : L("we_will_send_code"))
                        .foregroundColor(.secondary)
                }
                .padding(.top, 40)

                if let notice = auth.notice { Banner(text: notice) }
                if let error { Banner(text: error, color: Brand.red) }

                if codeSent { codeStep } else { phoneStep }
            }
            .padding(20)
        }
        .onDisappear { timer?.invalidate() }
    }

    private var phoneStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("phone_label")).font(.vh(.subheadline, .semibold))
            HStack {
                Text(AppConfig.countryCode).font(.vh(.title3, .semibold))
                TextField(L("phone_placeholder"), text: $phone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .font(.vh(.title3))
            }
            .padding(14)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(L("sms_note")).font(.vh(.footnote)).foregroundColor(.secondary)
            PrimaryButton(title: L("send_otp"), busy: busy, enabled: digits.count == 10) { send() }
        }
    }

    private var codeStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("••••••", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.custom("HostGrotesk-SemiBold", size: 32).monospacedDigit())
                .multilineTextAlignment(.center)
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onChange(of: code) { value in
                    let clean = String(value.filter(\.isNumber).prefix(6))
                    if clean != value { code = clean }
                }
            PrimaryButton(title: L("verify"), busy: busy, enabled: code.count == 6) { verify() }
            HStack {
                Text(L("didnt_get_code")).foregroundColor(.secondary)
                if resendIn > 0 {
                    Text(L("resend_in", String(resendIn))).foregroundColor(.secondary)
                } else {
                    Button(L("resend")) { send() }.disabled(busy)
                }
            }
            .font(.vh(.footnote))
            Button(L("back")) {
                codeSent = false; code = ""; error = nil
            }
            .font(.vh(.footnote))
        }
    }

    private func send() {
        busy = true; error = nil
        Task {
            do {
                try await auth.sendCode(to: digits)
                codeSent = true
                startResendTimer()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func verify() {
        busy = true; error = nil
        Task {
            do {
                try await auth.verify(code: code)
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func startResendTimer() {
        resendIn = 30
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
            Task { @MainActor in
                if resendIn > 0 { resendIn -= 1 } else { t.invalidate() }
            }
        }
    }
}
