import SwiftUI

/// One school's children in groups, so a plan is written once for everyone who
/// needs the same thing rather than child by child.
///
/// The server groups them by what their checks found (growth band, then
/// anaemia, then tooth decay) and hands each group a draft. A child who needs
/// something different is still one tap away on the class list.
struct DieticianGroupsView: View {
    let school: DieticianSchool

    @EnvironmentObject private var dietician: DieticianStore
    @State private var grade = ""

    private var data: DieticianCohorts? {
        dietician.cohortsSchoolId == school.id ? dietician.cohorts : nil
    }

    var body: some View {
        List {
            Section {
                Text([school.name, grade.isEmpty ? "All classes" : classTitle(grade)]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.vh(.subheadline)).foregroundColor(.secondary)
                if let error = dietician.cohortsError {
                    Banner(text: error, color: Brand.red)
                }
                // Built from the whole school's list, so picking one class
                // does not make the others disappear.
                if let grades = data?.grades, grades.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            DieticianChip(title: "All classes", selected: grade.isEmpty) { grade = "" }
                            ForEach(grades, id: \.self) { g in
                                DieticianChip(title: classTitle(g), selected: grade == g) { grade = g }
                            }
                        }
                    }
                }
            }

            // The twelve plans written before the camp. Shown even when no
            // checks are in yet: that is when they are meant to be written.
            Section {
                NavigationLink(value: DieticianRoute.precampPlans) {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.text.fill").foregroundColor(Brand.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Pre-camp diet plans").font(.vh(.body, .semibold))
                            Text("One plan per growth group, for girls and boys. Families get their child's plan when the results are released.")
                                .font(.vh(.caption)).foregroundColor(.secondary)
                        }
                        Spacer()
                        if let t = dietician.templates {
                            Text("\(t.ready) of \(t.templates.count)").font(.vh(.subheadline, .bold))
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let d = data, !d.cohorts.isEmpty {
                Section {
                    ForEach(d.cohorts) { cohort in
                        NavigationLink(value: DieticianRoute.cohort(school: school, grade: grade, cohort: cohort)) {
                            row(cohort)
                        }
                    }
                } header: {
                    Text("\(d.total) children with check results, in \(d.cohorts.count) "
                         + (d.cohorts.count == 1 ? "group" : "groups") + ". Most urgent first.")
                        .textCase(nil)
                }
            } else {
                Group {
                    if data == nil || dietician.cohortsLoading {
                        if data == nil, dietician.cohortsError != nil, !dietician.cohortsLoading {
                            EmptyState(icon: "wifi.exclamationmark", title: "The groups could not be loaded")
                        } else {
                            EmptyState(icon: "hourglass", title: "Loading…", subtitle: "One moment.")
                        }
                    } else {
                        EmptyState(icon: "person.3", title: "No checks to plan from yet",
                                   subtitle: "Groups appear once a camp's doctors have recorded growth "
                                       + "or teeth for these children.")
                    }
                }
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Plan by groups")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await dietician.loadCohorts(school.id, grade: grade) }
        .task(id: grade) { await dietician.loadCohorts(school.id, grade: grade) }
        .task { await dietician.loadTemplates() }
    }

    private func row(_ cohort: DieticianCohort) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "person.3.fill").foregroundColor(cohortColour(cohort))
            VStack(alignment: .leading, spacing: 3) {
                Text(cohort.label).font(.vh(.body, .semibold))
                Text(cohortSummaryLine(cohort)).font(.vh(.caption)).foregroundColor(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(cohort.summary.count)").font(.vh(.title3, .bold))
                Text("\(cohort.summary.withPlan) on a plan").font(.vh(.caption2)).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// "5 girls, 4 boys · 2 severe anaemia · 1 tooth decay".
func cohortSummaryLine(_ cohort: DieticianCohort) -> String {
    let s = cohort.summary
    return [
        "\(s.girls) girls, \(s.boys) boys",
        s.severeAnaemia > 0 ? "\(s.severeAnaemia) severe anaemia" : "",
        s.toothDecay > 0 ? "\(s.toothDecay) tooth decay" : "",
    ].filter { !$0.isEmpty }.joined(separator: " · ")
}

private func cohortColour(_ cohort: DieticianCohort) -> Color {
    if cohort.key.hasPrefix("SEVERE") || cohort.summary.severeAnaemia > 0 { return Brand.red }
    if cohort.key.hasPrefix("NORMAL") && !cohort.key.contains("+") { return Brand.green }
    if cohort.key.hasPrefix("UNKNOWN") && !cohort.key.contains("+") { return Brand.blue }
    return Brand.amber
}

/// The plan for one group, and who it goes to.
///
/// Opens on the server's draft with every child ticked: the group is the
/// reason they are here. The dietician can ask the model for a better draft,
/// edit it, untick anyone it does not suit, and send it to the rest.
struct DieticianCohortView: View {
    let school: DieticianSchool
    let grade: String
    let cohort: DieticianCohort

    @EnvironmentObject private var dietician: DieticianStore

    @State private var title: String
    @State private var guidance: String
    @State private var targets: [DietTarget]
    @State private var meals: [MenuMeal]
    @State private var source: String
    @State private var ticked: Set<String>
    @State private var busy = false
    @State private var drafting = false
    @State private var message = ""
    @State private var saved = 0

    init(school: DieticianSchool, grade: String, cohort: DieticianCohort) {
        self.school = school
        self.grade = grade
        self.cohort = cohort
        _title = State(initialValue: cohort.draft.title)
        _guidance = State(initialValue: cohort.draft.notes)
        _targets = State(initialValue: cohort.draft.targets)
        _meals = State(initialValue: cohort.draft.meals)
        _source = State(initialValue: cohort.draft.source)
        _ticked = State(initialValue: Set(cohort.children.map(\.kidId)))
    }

    /// The group as last read, so "has a plan" is right after a send.
    private var live: DieticianCohort {
        guard dietician.cohortsSchoolId == school.id,
              let fresh = dietician.cohorts?.cohorts.first(where: { $0.key == cohort.key }) else { return cohort }
        return fresh
    }

    private var allTicked: Bool { live.children.allSatisfy { ticked.contains($0.kidId) } }

    private var sendTitle: String {
        if busy { return "Saving…" }
        if ticked.isEmpty { return "Tick at least one child" }
        return ticked.count == 1 ? "Send to 1 family" : "Send to \(ticked.count) families"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(live.label).font(.vh(.title2, .bold))
                    Text([school.name, grade.isEmpty ? "All classes" : classTitle(grade)].joined(separator: " · "))
                        .font(.vh(.subheadline)).foregroundColor(.secondary)
                    Text(cohortSummaryLine(live)).font(.vh(.footnote)).foregroundColor(.secondary)
                }
                if saved > 0 {
                    Banner(text: "Sent to \(saved == 1 ? "1 family" : "\(saved) families"). "
                           + "Each child's earlier plan was kept as history.", color: Brand.green)
                }
                if !message.isEmpty { Banner(text: message, color: Brand.red) }

                planCard
                childrenCard

                PrimaryButton(title: sendTitle, busy: busy,
                              enabled: !busy && !ticked.isEmpty
                                  && (meals.hasFood || guidance.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10)) {
                    Task { await send() }
                }
                Text("Tap a name to open that child's record and write them a plan of their own.")
                    .font(.vh(.footnote)).foregroundColor(.secondary)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(live.label)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: The plan

    private var planCard: some View {
        Card {
            HStack {
                Text("The plan").font(.vh(.headline))
                Spacer()
                Pill(text: source == "AI" ? "Drafted by AI" : source == "TEMPLATE" ? "Your pre-camp plan" : "Starter draft",
                     color: source == "AI" || source == "TEMPLATE" ? Brand.orange : .secondary)
            }
            Text("A starting point. Change anything before you send it.")
                .font(.vh(.footnote)).foregroundColor(.secondary)
            TextFieldRow(label: "Title", value: $title)
            MenuEditorView(meals: $meals)
            DieticianTextArea(label: meals.hasFood ? "Notes for the family (optional)" : "What the family should do",
                              text: $guidance, minHeight: 160)
            Text("Targets").font(.vh(.subheadline, .semibold))
            ForEach(targets.indices, id: \.self) { i in
                HStack(alignment: .bottom, spacing: 6) {
                    TextFieldRow(label: "Such as", value: targetBinding(i, \.label))
                    TextFieldRow(label: "How much", value: targetBinding(i, \.value))
                    Button("Remove") { if i < targets.count { targets.remove(at: i) } }
                        .font(.vh(.footnote))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
            if targets.count < 8 {
                Button("Add a target") { targets.append(DietTarget(label: "", value: "")) }
                    .font(.vh(.footnote, .semibold))
                    .buttonStyle(.borderless)
            }
            Button {
                Task { await askAi() }
            } label: {
                Label(drafting ? "Working…" : "Draft with AI", systemImage: "sparkles")
                    .font(.vh(.subheadline, .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(busy || drafting)
            Text("The AI is told the group's make-up — ages, how many girls and boys, what was found — and never a child's name.")
                .font(.vh(.footnote)).foregroundColor(.secondary)
        }
    }

    /// A field of one target, safe against the row having just been removed.
    private func targetBinding(_ index: Int, _ field: WritableKeyPath<DietTarget, String>) -> Binding<String> {
        Binding(
            get: { index < targets.count ? targets[index][keyPath: field] : "" },
            set: { if index < targets.count { targets[index][keyPath: field] = $0 } }
        )
    }

    // MARK: Who it goes to

    private var childrenCard: some View {
        Card {
            HStack {
                Text("Children (\(ticked.count) of \(live.children.count) ticked)").font(.vh(.headline))
                Spacer()
                Button(allTicked ? "Untick all" : "Tick all") {
                    ticked = allTicked ? [] : Set(live.children.map(\.kidId))
                }
                .font(.vh(.footnote, .semibold))
                .buttonStyle(.borderless)
            }
            // Class by class, in school order; within a class by section, then name.
            ForEach(childrenByClass, id: \.grade) { group in
            Text((group.grade.isEmpty ? "Class not recorded" : classTitle(group.grade)) + " (\(group.kids.count))")
                .font(.vh(.footnote, .semibold)).foregroundColor(Brand.orange).padding(.top, 6)
            ForEach(group.kids) { child in
                HStack(spacing: 10) {
                    Button {
                        if ticked.contains(child.kidId) { ticked.remove(child.kidId) } else { ticked.insert(child.kidId) }
                    } label: {
                        Image(systemName: ticked.contains(child.kidId) ? "checkmark.square.fill" : "square")
                            .font(.vh(.title3))
                            .foregroundColor(ticked.contains(child.kidId) ? Brand.orange : .secondary)
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(child.name)
                    .accessibilityAddTraits(ticked.contains(child.kidId) ? .isSelected : [])

                    NavigationLink(value: DieticianRoute.child(kidId: child.kidId)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(child.name).font(.vh(.subheadline, .semibold)).foregroundColor(.primary)
                            Text(childLine(child)).font(.vh(.caption)).foregroundColor(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            }
        }
    }

    private var childrenByClass: [(grade: String, kids: [CohortChild])] {
        Dictionary(grouping: live.children) { $0.grade.trimmingCharacters(in: .whitespaces) }
            .sorted { classOrder($0.key, $1.key) }
            .map { (grade: $0.key, kids: $0.value.sorted {
                ($0.section.lowercased(), $0.name.lowercased()) < ($1.section.lowercased(), $1.name.lowercased())
            }) }
    }

    private func childLine(_ child: CohortChild) -> String {
        let anaemia: String
        switch child.anaemia {
        case "SEVERE": anaemia = "severe anaemia"
        case "MILD": anaemia = "anaemia"
        default: anaemia = ""
        }
        return [
            child.section.isEmpty ? "" : "Section \(child.section)",
            child.band,
            anaemia,
            child.toothDecay ? "tooth decay" : "",
            child.hasPlan ? "has a plan, will be replaced" : "",
        ].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: Network

    /// A new draft from the model replaces the text, which is still the
    /// dietician's to change before anything is sent.
    private func askAi() async {
        drafting = true
        defer { drafting = false }
        switch await dietician.cohortDraft(schoolId: school.id, key: cohort.key, grade: grade) {
        case .success(let draft):
            message = ""
            title = draft.title
            guidance = draft.notes
            targets = draft.targets
            // A draft without a menu leaves the one being written.
            if !draft.meals.isEmpty { meals = draft.meals }
            source = draft.source
        case .failure(let error):
            message = clinicianMessage(error, fallback: "No draft came back.")
        }
    }

    private func send() async {
        busy = true
        defer { busy = false }
        message = ""
        let kids = live.children.map(\.kidId).filter { ticked.contains($0) }
        let result = await dietician.saveCohortPlan(
            schoolId: school.id, grade: grade, kidIds: kids,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            focus: cohort.focus,
            guidance: guidance.trimmingCharacters(in: .whitespacesAndNewlines),
            targets: targets.filter { !$0.label.trimmingCharacters(in: .whitespaces).isEmpty },
            meals: meals)
        switch result {
        case .success(let n):
            saved = n
        case .failure(let error):
            message = clinicianMessage(error, fallback: "The plan was not saved.")
        }
    }
}

/// The twelve pre-camp plans: each growth group, with and without low
/// haemoglobin. Written before the camp; each family gets the one for their
/// child's group as soon as the results are released.
struct DieticianTemplatesView: View {
    @EnvironmentObject private var dietician: DieticianStore

    var body: some View {
        List {
            Section {
                Text("Write these before the camp. When a child's results are released, the family gets "
                     + "the plan for the child's group, with your number to phone about a milk intolerance "
                     + "or a food allergy.")
                    .font(.vh(.footnote)).foregroundColor(.secondary)
                if let error = dietician.templatesError {
                    Banner(text: error, color: Brand.red)
                }
            }
            // Six growth groups, written once for girls and once for boys.
            if let t = dietician.templates, !t.templates.isEmpty {
                ForEach([("+GIRLS", "Girls"), ("+BOYS", "Boys")], id: \.0) { sex, heading in
                    let part = t.templates.filter { $0.key.hasSuffix(sex) }
                    if !part.isEmpty {
                        Section {
                            ForEach(part) { template in
                                NavigationLink(value: DieticianRoute.precampPlan(key: template.key)) {
                                    HStack(spacing: 12) {
                                        Image(systemName: template.saved ? "checkmark.circle.fill" : "doc.text")
                                            .foregroundColor(template.saved ? Brand.green : Brand.blue)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(template.label).font(.vh(.body, .semibold))
                                            Text(template.title).font(.vh(.caption)).foregroundColor(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        Pill(text: template.saved ? "Written" : "Starter draft",
                                             color: template.saved ? Brand.green : .secondary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        } header: {
                            Text("\(heading) · \(part.filter(\.saved).count) of \(part.count) written").textCase(nil)
                        }
                    }
                }
            } else {
                EmptyState(icon: "hourglass", title: dietician.templatesLoading ? "Loading…" : "Nothing to show")
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Pre-camp diet plans")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await dietician.loadTemplates() }
        .task { await dietician.loadTemplates() }
    }
}

/// One pre-camp plan, to write or rewrite.
struct DieticianTemplateView: View {
    let key: String

    @EnvironmentObject private var dietician: DieticianStore

    @State private var loadedKey = ""
    @State private var title = ""
    @State private var guidance = ""
    @State private var targets: [DietTarget] = []
    @State private var meals: [MenuMeal] = []
    @State private var busy = false
    @State private var message = ""
    @State private var saved = false

    private var template: DietTemplate? {
        dietician.templates?.templates.first { $0.key == key }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let template {
                    Text(template.label).font(.vh(.title2, .bold))
                    if saved {
                        Banner(text: "Saved. Families in this group get it when their child's results are released.",
                               color: Brand.green)
                    }
                    if !message.isEmpty { Banner(text: message, color: Brand.red) }
                    Card {
                        Text(template.saved ? "Your plan for this group"
                             : "A starter draft. Change anything before you save it.")
                            .font(.vh(.footnote)).foregroundColor(.secondary)
                        TextFieldRow(label: "Title", value: $title)
                        MenuEditorView(meals: $meals)
                        DieticianTextArea(label: meals.hasFood ? "Notes for the family (optional)" : "What the family should do",
                                          text: $guidance, minHeight: 160)
                        Text("Targets").font(.vh(.subheadline, .semibold))
                        ForEach(targets.indices, id: \.self) { i in
                            HStack(alignment: .bottom, spacing: 6) {
                                TextFieldRow(label: "Such as", value: targetBinding(i, \.label))
                                TextFieldRow(label: "How much", value: targetBinding(i, \.value))
                                Button("Remove") { if i < targets.count { targets.remove(at: i) } }
                                    .font(.vh(.footnote))
                                    .buttonStyle(.borderless)
                                    .frame(minHeight: 44)
                            }
                        }
                        if targets.count < 8 {
                            Button("Add a target") { targets.append(DietTarget(label: "", value: "")) }
                                .font(.vh(.footnote, .semibold))
                                .buttonStyle(.borderless)
                        }
                    }
                    PrimaryButton(title: busy ? "Saving…" : "Save this group's plan", busy: busy,
                                  enabled: !busy && (meals.hasFood
                                      || guidance.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10)) {
                        Task { await save() }
                    }
                    Text("Families are asked to phone you before following it if their child has a milk "
                         + "intolerance or a food allergy.")
                        .font(.vh(.footnote)).foregroundColor(.secondary)
                } else {
                    EmptyState(icon: "hourglass", title: "Loading…")
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(template?.label ?? "Pre-camp plan")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .task {
            if dietician.templates == nil { await dietician.loadTemplates() }
            fill()
        }
    }

    /// Load the fields once, so a re-read of the list does not wipe what is being typed.
    private func fill() {
        guard loadedKey != key, let template else { return }
        loadedKey = key
        title = template.title
        guidance = template.notes
        targets = template.targets
        meals = template.meals
    }

    private func targetBinding(_ index: Int, _ field: WritableKeyPath<DietTarget, String>) -> Binding<String> {
        Binding(
            get: { index < targets.count ? targets[index][keyPath: field] : "" },
            set: { if index < targets.count { targets[index][keyPath: field] = $0 } }
        )
    }

    private func save() async {
        busy = true
        defer { busy = false }
        message = ""
        saved = false
        let result = await dietician.saveTemplate(
            key: key,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            guidance: guidance.trimmingCharacters(in: .whitespacesAndNewlines),
            targets: targets.filter { !$0.label.trimmingCharacters(in: .whitespaces).isEmpty },
            meals: meals)
        switch result {
        case .success: saved = true
        case .failure(let error): message = clinicianMessage(error, fallback: "The plan was not saved.")
        }
    }
}

/// "Class 5 B" for a chip or a subtitle. Some schools record the grade as
/// "Class 5" already, which used to come out as "Class Class 5".
func classTitle(_ label: String) -> String {
    let t = label.trimmingCharacters(in: .whitespaces)
    return t.lowercased().hasPrefix("class") ? t : "Class \(t)"
}

private let prePrimaryClasses = ["playgroup", "play group", "nursery", "pre-kg", "prekg", "pre kg", "lkg", "kg", "ukg"]

/// Classes in school order: pre-primary first, then 1, 2 … 12 by number (the
/// server sorts them as text, which puts 10 before 2), then anything else by
/// name, and a child with no class recorded last.
func classOrder(_ a: String, _ b: String) -> Bool {
    let ra = classRank(a), rb = classRank(b)
    if ra != rb { return ra < rb }
    return a.trimmingCharacters(in: .whitespaces).lowercased() < b.trimmingCharacters(in: .whitespaces).lowercased()
}

private func classRank(_ label: String) -> (Int, Int) {
    var t = label.trimmingCharacters(in: .whitespaces).lowercased()
    if t.hasPrefix("class") { t = String(t.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
    if t.isEmpty { return (3, 0) }
    if let pre = prePrimaryClasses.firstIndex(of: t) { return (0, pre) }
    if let n = Int(t.prefix { $0.isNumber }) { return (1, n) }
    return (2, 0)
}
