import SwiftUI
import FamilyControls

struct ScreenTimePickerView: View {
    
    @ObservedObject var categoryStore = ScreenTimeCategoryStore.shared
    @StateObject var familyControlsManager = FamilyControlsManager.shared
    
    @State private var showingPicker = false
    @State private var showingAuthAlert = false
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationView {
            Form {
                Section {
                    Toggle("Track Screen Time", isOn: Binding(
                        get: { categoryStore.isTrackingEnabled && !categoryStore.trackingOffPending },
                        set: { categoryStore.requestTrackingEnabled($0) }
                    ))
                        .tint(.blue)
                } footer: {
                    if categoryStore.trackingOffPending {
                        Text("You've already used tracked apps today, so tracking turns off tomorrow. Until then your apps are still tracked and can still lock.")
                            .foregroundColor(.orange)
                    } else {
                        Text("When enabled, time spent in selected apps and categories will count against your daily points.")
                    }
                }
                
                if categoryStore.isTrackingEnabled {
                    Section {
                        if familyControlsManager.isAuthorized {
                            // Show current selection summary
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Tracked Apps & Categories")
                                        .font(.headline)
                                    Text(categoryStore.selectionSummary)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("Change") {
                                    showingPicker = true
                                }
                                .foregroundColor(.blue)
                            }
                            .padding(.vertical, 4)
                        } else {
                            // Not authorized yet
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Screen Time Access Required")
                                    .font(.headline)
                                Text("Texercise needs permission to see your installed apps and categories.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                
                                Button {
                                    Task {
                                        await familyControlsManager.requestAuthorization()
                                    }
                                } label: {
                                    HStack {
                                        Image(systemName: "lock.shield.fill")
                                        Text("Grant Access")
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .padding(.vertical, 4)
                            
                            if let error = familyControlsManager.authorizationError {
                                Text(error)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                    } header: {
                        Text("Apps & Categories")
                    } footer: {
                        if categoryStore.pendingSelection != nil {
                            Text("You've already used tracked apps today, so this change starts tomorrow. Until then, the apps below are still tracked and can still lock.")
                                .foregroundColor(.orange)
                        } else if categoryStore.addedAppsCountFromTomorrow {
                            Text("Apps and sites you added today lock along with the rest right away. Their minutes start counting tomorrow, since today's tracking is already running.")
                                .foregroundColor(.orange)
                        } else {
                            Text("Select which apps, categories and websites count against your screen time points. Websites are tracked in Safari.")
                        }
                    }
                    
                    // Show selected apps/categories list if any
                    if familyControlsManager.isAuthorized && categoryStore.hasSelection {
                        Section("Currently Tracking") {
                            // Names and icons come from FamilyControls' Label(token).
                            // The app only ever sees opaque tokens, so reading
                            // localizedDisplayName here returns nil ("Unknown App").
                            ForEach(Array(categoryStore.activitySelection.categoryTokens), id: \.self) { token in
                                Label(token)
                            }

                            ForEach(Array(categoryStore.activitySelection.applicationTokens), id: \.self) { token in
                                Label(token)
                            }

                            ForEach(Array(categoryStore.activitySelection.webDomainTokens), id: \.self) { token in
                                Label(token)
                            }
                        }
                        
                        Section {
                            Button("Clear All Selections") {
                                categoryStore.requestSelection(FamilyActivitySelection())
                            }
                            .foregroundColor(.red)
                        }
                    }
                }
            }
            .navigationTitle("Screen Time Tracking")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .familyActivityPicker(
                isPresented: $showingPicker,
                selection: Binding(
                    get: { categoryStore.selectionForPicker },
                    set: { categoryStore.requestSelection($0) }
                )
            )
            .onAppear {
                familyControlsManager.checkAuthorization()
            }
        }
    }
}

#Preview {
    ScreenTimePickerView()
}
