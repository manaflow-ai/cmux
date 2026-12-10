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
        dockRow.spacing = 2
        dockRow.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        // A narrow pane drops the least needed controls instead of drawing them over each other.
        // The divider leaves just before the last capture button, so it never ends the row.
        let drop: [(NSView, Float)] = [(notesField, 150), (sendButton, 200), (recordButton, 300), (dockDivider, 349),
                                       (shotButton, 350), (lockButton, 400), (switcherButton, 405), (homeButton, 410)]
        for (view, priority) in drop { dockRow.setVisibilityPriority(NSStackView.VisibilityPriority(rawValue: priority), for: view) }
        let dock = PhoneTabChrome.glass(dockRow, radius: 22)
        let pill = PhoneTabChrome.glass(PhoneTabChrome.inset(picker, horizontal: 14), radius: 16)
        screen.setAccessibilityLabel(PhoneStrings.screenLabel)
        connectScreen()
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.lineBreakMode = .byTruncatingMiddle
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
            dock.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
            dock.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),
            notesField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            status.centerXAnchor.constraint(equalTo: centerXAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bootButton.centerXAnchor.constraint(equalTo: screen.centerXAnchor),
            bootButton.centerYAnchor.constraint(equalTo: screen.centerYAnchor),
        ])
    }

    @objc private func pickDevice() {
        guard let text = picker.selectedItem?.representedObject as? String, let id = PhoneDeviceID(text) else { return }
        select(id)
    }

    @objc private func boot() {
        guard let id = deviceID else { return }
        status.stringValue = PhoneStrings.booting
        run { try await $0.boot(id) }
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
