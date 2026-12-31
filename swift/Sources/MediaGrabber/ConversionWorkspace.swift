import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MorganBackendClient

struct ConversionWorkspace: View {
    let worker: WorkerConfiguration
    @ObservedObject var library: LibraryStore
    @Binding var requestedSource: URL?
    let isVisible: Bool
    let activity: NativeReadinessCheck
    @State private var source: URL?
    @State private var destination: URL?
    @State private var choosingSource = false
    @State private var choosingDestination = false
    @State private var converting = false
    @State private var conversion: Task<Void, Never>?
    @State private var stopping = false
    @State private var percent: Int?
    @State private var preset: NativeLocalConversion.Preset = .quickTime
    @State private var resolution: NativeLocalConversion.Resolution = .original
    @State private var keepSubtitles = true
    @State private var advancedOptions = false
    @State private var message = "Choose a local video to make an MP4 copy."
    @State private var output: URL?
    @State private var outputAdded = false
    @State private var libraryWork: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                settings
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            Divider()
            actions
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .onAppear {
            acceptRequestedSource()
            #if DEBUG
            if let sample = NativeWindowSmoke.conversionFixture() {
                prepareSource(sample)
                destination = NativeWindowSmoke.fixtureDirectory()
                advancedOptions = true
            }
            #endif
        }
        .onChange(of: requestedSource) { _ in acceptRequestedSource() }
        .onChange(of: converting) { if !$0 { acceptRequestedSource() } }
        .onChange(of: isVisible) { if !$0 { libraryWork?.cancel() } }
        #if DEBUG
        .task(id: isVisible) { @MainActor in
            if isVisible { NativeWindowSmoke.recordConversionWorkspace() }
        }
        #endif
        .onDisappear { stop(); libraryWork?.cancel() }
        .fileImporter(isPresented: $choosingSource, allowedContentTypes: LocalMediaCatalog.videoPickerTypes) { result in
            if case .success(let url) = result { prepareSource(url) }
        }
        .background {
            Color.clear.fileImporter(isPresented: $choosingDestination, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { destination = url; output = nil; outputAdded = false }
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Convert").font(.title2.bold())
            Text(message).foregroundColor(.secondary)
            HStack {
                Button("Choose Video…") { choosingSource = true }.disabled(converting)
                if let source { Text(source.lastPathComponent).lineLimit(1) }
            }
            Picker("Preset", selection: $preset) {
                ForEach(NativeLocalConversion.Preset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .disabled(converting)
            Text(preset.detail).foregroundColor(.secondary)
            DisclosureGroup("Advanced Options", isExpanded: $advancedOptions) {
                Picker("Resolution", selection: $resolution) {
                    ForEach(NativeLocalConversion.Resolution.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .disabled(preset == .remux)
                Toggle("Keep subtitles where supported", isOn: $keepSubtitles)
            }
            .disabled(converting)
            HStack {
                Button("Choose Output Folder…") { choosingDestination = true }.disabled(converting)
                if let destination { Text(destination.path).lineLimit(1).truncationMode(.middle) }
            }
            Text("The original file stays unchanged. The copy goes into a new folder.").foregroundColor(.secondary)
            if let source {
                Text(NativeLocalConversion.outputName(for: source))
                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("Output filename: \(NativeLocalConversion.outputName(for: source))")
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if converting {
                HStack {
                    if let percent, !stopping {
                        ProgressView(value: Double(percent), total: 100) {
                            Text(percent >= 92 ? "Verifying copy…" : "Converting…")
                        } currentValueLabel: {
                            Text("\(percent)%").monospacedDigit()
                        }
                    } else {
                        ProgressView(stopping ? "Stopping…" : "Preparing conversion…")
                    }
                    Button("Stop Conversion") { stop() }
                        .disabled(stopping || !isVisible)
                        .keyboardShortcut(.cancelAction)
                }
            } else {
                Button("Convert to MP4", action: convert)
                    .disabled(!isVisible || source == nil || destination == nil)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("convert-start")
            }
            if let output {
                HStack {
                    Button("Show Converted File") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    Button(outputAdded ? "Added to Library" : "Add to Library") { addToLibrary(output) }
                        .disabled(outputAdded || library.saving || libraryWork != nil)
                }
            }
        }
    }

    private func stop() {
        guard let conversion, !stopping else { return }
        stopping = true
        conversion.cancel()
    }

    private func acceptRequestedSource() {
        guard let requested = requestedSource, !converting else { return }
        requestedSource = nil
        prepareSource(requested)
    }

    private func prepareSource(_ requested: URL) {
        guard !converting else { return }
        output = nil
        outputAdded = false
        let scoped = requested.startAccessingSecurityScopedResource()
        defer { if scoped { requested.stopAccessingSecurityScopedResource() } }
        guard NativeLocalConversion.canPrepare(requested) else {
            source = nil
            message = "The selected video is unavailable. Reconnect its drive or choose another file."
            return
        }
        source = requested
        message = "Choose an output folder and preset, then convert when you’re ready."
    }

    @MainActor
    private func addToLibrary(_ output: URL) {
        guard libraryWork == nil else { return }
        libraryWork = Task { @MainActor in
            defer { libraryWork = nil }
            let result = await ConversionLibraryImport.run(output, to: library)
            guard !Task.isCancelled, self.output == output else { return }
            switch result {
            case .added, .alreadyListed:
                outputAdded = true
                message = "The converted copy is in your Library."
            case .unavailable:
                message = "The converted copy is unavailable. Check the output folder or reconnect its drive."
            case .saveFailed:
                message = "The converted copy was kept, but the Library couldn’t save its reference."
            }
        }
    }

    private func convert() {
        guard isVisible, !converting, let source, let destination else { return }
        converting = true
        activity.beginConversion()
        stopping = false
        percent = nil
        let selectedPreset = preset
        let selectedResolution = preset == .remux ? .original : resolution
        let includeSubtitles = keepSubtitles
        output = nil
        outputAdded = false
        conversion = Task { @MainActor in
            let sourceAccess = source.startAccessingSecurityScopedResource()
            let destinationAccess = destination.startAccessingSecurityScopedResource()
            defer {
                if sourceAccess { source.stopAccessingSecurityScopedResource() }
                if destinationAccess { destination.stopAccessingSecurityScopedResource() }
                converting = false
                activity.endConversion()
                stopping = false
                conversion = nil
            }
            let (updates, progress) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = Task { @MainActor in
                for await value in updates where !stopping { percent = value }
            }
            defer { observer.cancel() }
            do {
                output = try await NativeLocalConversion.convert(source, in: destination, worker: worker,
                                                                 preset: selectedPreset, resolution: selectedResolution,
                                                                 keepSubtitles: includeSubtitles, progress: progress)
                message = "Conversion complete. The original was kept."
            } catch is CancellationError {
                message = "Conversion stopped. The original was kept."
            } catch NativeLocalConversion.Failure.incompatiblePreset {
                message = "This preset cannot be used with the source or the available codecs. Try QuickTime Compatible. The original was kept."
            } catch NativeLocalConversion.Failure.outputAlreadyExists {
                message = "A file with that name appeared in the output folder. It was not overwritten. Start again to create a fresh folder."
            } catch NativeLocalConversion.Failure.storageFull {
                message = "There isn’t enough space for the converted copy. Free some space or select another folder. The original was kept."
            } catch NativeLocalConversion.Failure.destinationChanged {
                message = "The output folder moved or became unavailable. Reconnect the drive or choose another folder. The original was kept."
            } catch {
                message = "Conversion couldn’t finish. Check the source, preset, destination, and bundled media tools. The original was kept."
            }
        }
    }
}
