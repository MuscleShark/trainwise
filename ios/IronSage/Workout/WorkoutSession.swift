import Foundation
import IronSageCore
import IronSageStore
import SwiftUI
import UserNotifications

/// The workout being logged. Every change is saved to the phone at once, so closing
/// the app mid-workout loses nothing.
@MainActor
@Observable
final class WorkoutSession: Identifiable {
    private(set) var workout: Workout
    private(set) var restTimer: RestTimer?
    /// Exercises marked done, folded to one row at the bottom so the next one is in
    /// reach. Kept on the phone with the workout's id, so hiding the screen or closing
    /// the app keeps them folded; not sent to the API.
    private(set) var doneExerciseIDs: Set<UUID> = []

    /// The Reorder sheet is open: asked for from any exercise's menu.
    var isReordering = false

    /// The exercises still to do, in the order they'll be done. Editing a finished
    /// workout, every exercise.
    var upcoming: [WorkoutExercise] {
        isEditing ? workout.exercises : workout.exercises.filter { !doneExerciseIDs.contains($0.id) }
    }

    /// The exercises marked done, in the order they were done: shown last, folded.
    var finished: [WorkoutExercise] {
        isEditing ? [] : workout.exercises.filter { doneExerciseIDs.contains($0.id) }
    }

    @ObservationIgnored private let store: LocalStore
    /// Each exercise's suggestion, worked out once: it explains how the sets were
    /// planned, so it shouldn't change while they are logged.
    @ObservationIgnored private var suggestions: [UUID: NextSession.Suggestion] = [:]
    /// The workout before editing started; only set when editing a finished workout.
    @ObservationIgnored private let original: Workout?

    var id: UUID { workout.id }

    /// Editing a finished workout from History rather than logging one.
    var isEditing: Bool { original != nil }

    init(workout: Workout, store: LocalStore) {
        self.workout = workout
        self.store = store
        original = workout.isInProgress ? nil : workout
        if workout.isInProgress {
            doneExerciseIDs = DoneExercises.load(for: workout.id)
        }
    }

    /// Starts and saves a new workout.
    static func start(title: String = String(appLocalized: "Workout"), exercises: [WorkoutExercise] = [], templateID: UUID? = nil, store: LocalStore) -> WorkoutSession {
        let workout = Workout(title: title, templateId: templateID, startedAt: .now, exercises: exercises)
        store.save(workout)
        return WorkoutSession(workout: workout, store: store)
    }

    /// Why an exercise's sets were planned as they are; nil when editing a finished
    /// workout or when the exercise was removed from the catalog.
    func suggestion(for item: WorkoutExercise, template: TemplateExercise?) -> NextSession.Suggestion? {
        guard !isEditing else { return nil }
        if let cached = suggestions[item.id] { return cached }
        let context = store.nextSessionContext(at: workout.startedAt, before: workout.startedAt)
        let suggestion = store.suggestion(for: item.exerciseId, template: template, context: context)
        suggestions[item.id] = suggestion
        return suggestion
    }

    /// Starts a workout that follows a template day, with the suggested sets, adjusted
    /// by the AI coach's advice when there is some for this day.
    static func start(_ day: TemplateDay, of template: Template, store: LocalStore, advice: CoachAdvice? = nil) -> WorkoutSession {
        let planned = WorkoutLog.exercises(for: day, exercises: store.exercises, context: store.nextSessionContext())
        let title = template.days.count > 1
            ? "\(template.name(chinese: AppLanguage.isChinese)) · \(day.name(chinese: AppLanguage.isChinese))"
            : template.name(chinese: AppLanguage.isChinese)
        return start(
            title: String(title.prefix(120)),
            exercises: advice.map { Coach.applying($0, to: planned) } ?? planned,
            templateID: template.id,
            store: store
        )
    }

    func update(_ change: (inout Workout) -> Void) {
        change(&workout)
        // The title field may be empty while someone types; the API needs a name.
        var saved = workout
        if saved.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saved.title = String(appLocalized: "Workout")
        }
        store.save(saved)
    }

    func add(_ exercise: Exercise) {
        let context = store.nextSessionContext(at: workout.startedAt, before: workout.startedAt)
        update { $0.exercises.append(WorkoutLog.adding(exercise, context: context)) }
    }

    /// Marks a set done (or not done), starting the rest timer when it is done.
    func toggleCompleted(setID: UUID, in exerciseID: UUID) {
        guard let e = workout.exercises.firstIndex(where: { $0.id == exerciseID }),
              let s = workout.exercises[e].sets.firstIndex(where: { $0.id == setID })
        else { return }
        let completing = !workout.exercises[e].sets[s].isCompleted
        let completedAt = isEditing ? workout.endedAt : .now
        update { $0.exercises[e].sets[s].completedAt = completing ? completedAt : nil }
        let item = workout.exercises[e]
        let exercise = store.exercises[item.exerciseId]
        // No rest after cardio.
        if completing && !isEditing && exercise?.isCardio != true {
            let seconds = item.restSeconds ?? exercise?.defaultRestSeconds ?? 120
            startRest(RestTimer(exerciseName: store.exerciseName(item.exerciseId), seconds: seconds))
        }
    }

    /// Folds an exercise once it's done and moves it after the others done, so the
    /// workout keeps the order it was done in; or opens it again, as the next to do.
    func setDone(_ done: Bool, exerciseID: UUID) {
        guard let item = workout.exercises.first(where: { $0.id == exerciseID }) else { return }
        if done {
            doneExerciseIDs.insert(exerciseID)
            arrange(finished: finished.filter { $0.id != exerciseID } + [item], upcoming: upcoming)
        } else {
            doneExerciseIDs.remove(exerciseID)
            arrange(finished: finished, upcoming: [item] + upcoming.filter { $0.id != exerciseID })
        }
        DoneExercises.save(doneExerciseIDs, for: workout.id)
    }

    /// Makes an exercise the next to do, as when its machine comes free.
    func doNext(_ exerciseID: UUID) {
        guard let item = upcoming.first(where: { $0.id == exerciseID }) else { return }
        arrange(finished: finished, upcoming: [item] + upcoming.filter { $0.id != exerciseID })
    }

    /// Reorders the exercises still to do (all of them, editing a finished workout).
    func moveUpcoming(fromOffsets source: IndexSet, toOffset destination: Int) {
        var moved = upcoming
        moved.move(fromOffsets: source, toOffset: destination)
        arrange(finished: finished, upcoming: moved)
    }

    /// The workout's exercises: those done first, in the order they were done (as the
    /// finished workout records them), then the rest. The screen shows them the other
    /// way round.
    private func arrange(finished: [WorkoutExercise], upcoming: [WorkoutExercise]) {
        let order = (finished + upcoming).map(\.id)
        update { workout in
            let byID = Dictionary(uniqueKeysWithValues: workout.exercises.map { ($0.id, $0) })
            workout.exercises = order.compactMap { byID[$0] }
        }
    }

    /// Adds cardio logged in the add-cardio sheet, already done.
    func addCardio(_ exercise: Exercise, set: WorkoutSet) {
        var done = set
        done.completedAt = isEditing ? workout.endedAt : .now
        update { $0.exercises.append(WorkoutExercise(exerciseId: exercise.id, sets: [done])) }
    }

    /// Moves cardio the Watch recorded (imported on its own) into this workout. The
    /// copies get new ids: the server keeps the deleted workout's rows under the old ones.
    func absorb(_ recorded: Workout) {
        let moved = recorded.exercises.map { item in
            var copy = item
            copy.id = UUID()
            copy.sets = item.sets.map { var set = $0; set.id = UUID(); return set }
            return copy
        }
        update { $0.exercises += moved }
        store.deleteWorkout(id: recorded.id)
    }

    func addSet(to exerciseID: UUID) {
        update { workout in
            guard let e = workout.exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
            let last = workout.exercises[e].sets.last
            workout.exercises[e].sets.append(WorkoutSet(
                setType: last?.setType == .warmup ? .working : (last?.setType ?? .working),
                reps: last?.reps,
                weightKg: last?.weightKg
            ))
        }
    }

    // MARK: Rest

    func extendRest(by seconds: Int) {
        guard var timer = restTimer else { return }
        timer.extend(by: seconds)
        startRest(timer)
    }

    func skipRest() {
        restTimer = nil
        RestNotifications.cancel()
        RestActivityController.end()
    }

    private func startRest(_ timer: RestTimer) {
        restTimer = timer
        RestNotifications.schedule(for: timer)
        RestActivityController.show(timer, workoutStartedAt: workout.startedAt)
    }

    // MARK: End

    /// Ends the workout, dropping sets that were never done and exercises left empty.
    func finish() {
        skipRest()
        DoneExercises.clear()
        // Cardio the Watch recorded during the workout belongs to it.
        let end = Date.now
        for recorded in store.finishedWorkouts where recorded.isFromAppleWatch {
            if let recordedEnd = recorded.endedAt, WorkoutHealth.isSameSession((workout.startedAt, end), (recorded.startedAt, recordedEnd)) {
                absorb(recorded)
            }
        }
        update { workout in
            workout.endedAt = end
            for index in workout.exercises.indices {
                workout.exercises[index].sets.removeAll { !$0.isCompleted }
            }
            workout.exercises.removeAll { $0.sets.isEmpty }
        }
    }

    /// Ends editing a finished workout: sets with reps count as done, empty ones go.
    func saveEdits() {
        update { workout in
            let endedAt = workout.endedAt
            for e in workout.exercises.indices {
                workout.exercises[e].sets = workout.exercises[e].sets.compactMap { set in
                    if set.isCompleted { return set }
                    guard set.reps != nil else { return nil }
                    var done = set
                    done.completedAt = endedAt
                    return done
                }
            }
            workout.exercises.removeAll { $0.sets.isEmpty }
        }
    }

    /// Undoes everything since editing started.
    func revertEdits() {
        guard let original else { return }
        workout = original
        store.save(original)
    }

    func discard() {
        skipRest()
        DoneExercises.clear()
        store.deleteWorkout(id: workout.id)
    }

    var hasUnfinishedSets: Bool {
        workout.exercises.contains { $0.sets.contains { !$0.isCompleted } }
    }

    var hasCompletedSets: Bool {
        workout.exercises.contains { $0.sets.contains(where: \.isCompleted) }
    }
}

/// The exercises marked done in the workout in progress. There is one workout in
/// progress at a time, so one entry: its id and the exercises.
private enum DoneExercises {
    private static let key = "IronSage.workout.doneExercises"

    static func load(for workoutID: UUID) -> Set<UUID> {
        guard let saved = UserDefaults.standard.stringArray(forKey: key),
              saved.first == workoutID.uuidString
        else { return [] }
        return Set(saved.dropFirst().compactMap(UUID.init(uuidString:)))
    }

    static func save(_ ids: Set<UUID>, for workoutID: UUID) {
        UserDefaults.standard.set([workoutID.uuidString] + ids.map(\.uuidString), forKey: key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// A notification when rest is over, so it reaches a locked phone. It is time
/// sensitive, so a Focus such as Sleep lets it through (unless it's turned off in
/// Settings › Notifications › IronSage). There is only ever one: a new rest, skipping
/// it or coming back to the app removes the last.
enum RestNotifications {
    private static let id = "rest-timer"

    static func schedule(for timer: RestTimer) {
        cancel()
        let center = UNUserNotificationCenter.current()
        let seconds = timer.remaining()
        guard seconds > 1 else { return }
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = String(appLocalized: "Rest is over")
            content.body = String(appLocalized: "Get ready for your next set.")
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    /// Removes the coming notification and the one already on the lock screen.
    static func cancel() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        removeDelivered()
    }

    /// Removes the notification already on the lock screen: back in the app, the rest
    /// bar says rest is over.
    static func removeDelivered() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    }
}
