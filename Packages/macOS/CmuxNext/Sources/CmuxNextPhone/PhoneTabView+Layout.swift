import AppKit

extension PhoneTabView {
    /// The tab is a canvas around the phone: the device picker in a pill at the top, the phone in its
    /// outline in the middle, its controls in one glass dock under it (Home, App Switcher, Lock |
    /// Screenshot, Record | the recording's notes and Send to Chief), and one quiet status line. A shut
    /// down phone shows its empty outline with a Boot button on it.
    func build() {
        wantsLayer = true
        picker.target = self
        picker.action = #selector(pickDevice)
        PhoneTabChrome.stylePicker(picker)
        PhoneTabChrome.styleBoot(bootButton, title: PhoneStrings.boot, target: self, action: #selector(boot))
        let icons: [(NSButton, String, String, Selector)] = [
            (homeButton, PhoneStrings.home, "house", #selector(pressHome)),
            (switcherButton, PhoneStrings.appSwitcher, "square.stack", #selector(pressAppSwitcher)),
            (lockButton, PhoneStrings.lock, "lock", #selector(pressLock)),
            (shotButton, PhoneStrings.screenshot, "camera", #selector(screenshot)),
            (recordButton, PhoneStrings.record, "record.circle", #selector(toggleRecording)),
            (sendButton, PhoneStrings.sendToChief, "paperplane", #selector(sendToChief)),
        ]
        for (button, title, symbol, action) in icons {
            PhoneTabChrome.styleIcon(button, title: title, symbol: symbol, target: self, action: action)
        }
        notesField.placeholderString = PhoneStrings.notesPlaceholder
        notesField.isHidden = true
        notesField.isBordered = false
        notesField.drawsBackground = false
        notesField.font = .systemFont(ofSize: NSFont.systemFontSize)
        let dockRow = NSStackView(views: [homeButton, switcherButton, lockButton, dockDivider,
                                          shotButton, recordButton, notesField, sendButton])
        dockRow.orientation = .horizontal
        dockRow.edgeInsets = NSEdgeInsets(top: 0, left: PhoneDockFit.inset, bottom: 0, right: PhoneDockFit.inset)
        dockRow.spacing = PhoneDockFit.spacing
        let dock = PhoneTabChrome.glass(dockRow, height: PhoneDockFit.height)
        let pill = PhoneTabChrome.glass(PhoneTabChrome.inset(picker, horizontal: 14), height: 28)
        screen.setAccessibilityLabel(PhoneStrings.screenLabel)
        connectScreen()
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.lineBreakMode = .byTruncatingTail // a sentence, not a path: "Recording the…", never "Recor…e log."
        // One line, always: a long sentence truncates instead of growing the label over the screen.
        status.usesSingleLineMode = true
        status.maximumNumberOfLines = 1
        status.alignment = .center
        for view in [screen, pill, dock, status, bootButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
            screen.topAnchor.constraint(equalTo: pill.bottomAnchor, constant: 14),
            screen.centerXAnchor.constraint(equalTo: centerXAnchor),
            screen.widthAnchor.constraint(equalTo: widthAnchor, constant: -40),
            screen.bottomAnchor.constraint(equalTo: dock.topAnchor, constant: -16),
            dock.centerXAnchor.constraint(equalTo: centerXAnchor),
            dock.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -PhoneDockFit.margin),
            dock.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),
            notesField.widthAnchor.constraint(equalToConstant: PhoneDockFit.notesWidth),
            status.centerXAnchor.constraint(equalTo: centerXAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bootButton.centerXAnchor.constraint(equalTo: screen.centerXAnchor),
            bootButton.centerYAnchor.constraint(equalTo: screen.centerYAnchor),
        ])
    }

    /// Shows the dock controls ``dockWanted`` names that fit the pane's width (``PhoneDockFit``).
    func fitDock() {
        let controls: [(PhoneDockFit.Control, NSView)] = [(.home, homeButton), (.switcher, switcherButton), (.lock, lockButton),
                                                          (.screenshot, shotButton), (.record, recordButton),
                                                          (.notes, notesField), (.send, sendButton)]
        let wanted = Set(controls.filter { pair in dockWanted.contains { $0 === pair.1 } }.map(\.0))
        let fit = PhoneDockFit.fit(wanted, width: bounds.width - PhoneDockFit.margin, recording: service.recording != nil)
        for (control, view) in controls where view.isHidden == fit.shown.contains(control) { view.isHidden.toggle() }
        if dockDivider.isHidden == fit.divider { dockDivider.isHidden.toggle() }
    }

    @objc private func pickDevice() {
        guard let text = picker.selectedItem?.representedObject as? String, let id = PhoneDeviceID(text) else { return }
        select(id)
    }

    @objc private func boot() {
        // One boot at a time: a second click while it starts asked simctl to boot a booting phone.
        guard let id = deviceID, bootingID != id else { return }
        bootingID = id
        status.stringValue = PhoneStrings.booting
        syncControls()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.service.boot(id)
            } catch {
                self.bootingID = nil
                self.syncControls()
                if self.deviceID == id { self.show(error) }
                return
            }
            self.bootingID = nil
            // A screen watched while the phone was still starting stays black or on the boot logo, and one that
            // failed then left its error up: now that it has finished starting (the boot waits), start over.
            guard !self.closed, self.deviceID == id else { return }
            if self.status.stringValue == PhoneStrings.booting { self.status.stringValue = "" }
            self.stopLive()
            self.syncControls()
            self.reloadFrame()
        }
    }

    @objc private func pressHome() { press(.home) }
    @objc private func pressLock() { press(.lock) }
    @objc private func pressAppSwitcher() { press(.appSwitch) }

    private func press(_ button: PhoneButton) {
        guard let id = deviceID else { return }
        run { try await $0.send(.button(button), to: id) }
    }

    @objc private func screenshot() {
        guard let id = deviceID else { return }
        run { service in
            let file = try await service.screenshot(id)
            self.status.stringValue = PhoneStrings.saved(file.path)
        }
    }

    @objc private func toggleRecording() {
        guard let id = deviceID else { return }
        if service.recording != nil {
            run { service in
                let done = try await service.stopRecording(notes: self.notesField.stringValue)
                self.notesField.stringValue = ""
                self.status.stringValue = PhoneStrings.saved(done.folder.path)
            }
        } else {
            run { try await $0.startRecording(id) }
        }
    }

    @objc private func sendToChief() {
        run { service in
            _ = try await service.sendFeedback(notes: self.notesField.stringValue)
            self.notesField.stringValue = ""
            self.status.stringValue = PhoneStrings.sent
        }
    }


    private func run(_ work: @escaping @MainActor (PhoneService) async throws -> Void) {
        Task { [weak self] in
            guard let self else { return }
            do { try await work(self.service) } catch { self.show(error) }
        }
    }
}
