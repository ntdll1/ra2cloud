import Foundation

// MARK: - Pure-English Presentation & Validation Helpers for HTPlatform UI

enum RA2HTPlatformPresentation {
    struct StatusSummary: Equatable {
        let title: String
        let subtitle: String?
        let detail: String
        let isAuthenticated: Bool
        let requiresNicknameSetup: Bool
    }

    static func accountStatusSummary(
        for phase: RA2HTConnectionPhase,
        now: Date = Date()
    ) -> StatusSummary {
        switch phase {
        case .disconnected(let reason):
            let clean = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return StatusSummary(
                title: "Not Signed In",
                subtitle: clean.isEmpty ? "Sign in with your HTPlatform account to browse and join rooms." : clean,
                detail: "Sign In",
                isAuthenticated: false,
                requiresNicknameSetup: false
            )
        case .connecting(let serverId):
            return StatusSummary(
                title: "Connecting...",
                subtitle: "Opening TCP connection to \(serverId)",
                detail: "Working",
                isAuthenticated: false,
                requiresNicknameSetup: false
            )
        case .connectedUnauthenticated(_, let pingMs):
            let pingNote = pingMs.map { "Connected (\($0) ms). Sign in to enter the lobby." }
                ?? "Connected to gateway. Sign in to enter the lobby."
            return StatusSummary(
                title: "Sign In Required",
                subtitle: pingNote,
                detail: "Sign In",
                isAuthenticated: false,
                requiresNicknameSetup: false
            )
        case .authenticating(let serverId):
            return StatusSummary(
                title: "Signing In...",
                subtitle: "Verifying credentials with \(serverId)",
                detail: "Working",
                isAuthenticated: false,
                requiresNicknameSetup: false
            )
        case .nicknameSetupRequired(let uid):
            return StatusSummary(
                title: "Display Nickname Required",
                subtitle: "Account UID \(uid) needs an initial display nickname before joining rooms.",
                detail: "Set Up",
                isAuthenticated: false,
                requiresNicknameSetup: true
            )
        case .authenticated(let profile):
            return StatusSummary(
                title: "\(profile.nickname) (UID \(profile.uid))",
                subtitle: profileSubtitle(for: profile, now: now),
                detail: "Account",
                isAuthenticated: true,
                requiresNicknameSetup: profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        case .reconnecting(let attempt):
            return StatusSummary(
                title: "Reconnecting (Attempt \(max(1, attempt)))...",
                subtitle: "Restoring active session token over TCP",
                detail: "Working",
                isAuthenticated: false,
                requiresNicknameSetup: false
            )
        }
    }

    static func membershipSummary(for profile: RA2HTUserProfile, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"

        if let svip = profile.svipExpiresAt, svip > now {
            return "SVIP (Until \(formatter.string(from: svip)))"
        }
        if let vip = profile.vipExpiresAt, vip > now {
            return "VIP (Until \(formatter.string(from: vip)))"
        }
        return "Standard"
    }

    static func profileSubtitle(for profile: RA2HTUserProfile, now: Date = Date()) -> String {
        var parts: [String] = ["EXP \(profile.experience)"]
        let tier = membershipSummary(for: profile, now: now)
        if tier != "Standard" {
            parts.append(tier)
        }
        if profile.isMuted {
            parts.append("Chat Muted")
        }
        if let banner = profile.warningBanner?.trimmingCharacters(in: .whitespacesAndNewlines),
           !banner.isEmpty
        {
            parts.append("Notice: \(banner)")
        }
        return parts.joined(separator: " · ")
    }

    static func latencyText(for latencyMs: Int?) -> String {
        guard let ms = latencyMs else {
            return "Not Probed"
        }
        if ms < 0 {
            return "Unreachable"
        }
        return "\(ms) ms"
    }

    static func activeServerSummary(
        nodes: [RA2HTServerNode],
        activeId: String
    ) -> (title: String, detail: String) {
        if let active = nodes.first(where: { $0.id == activeId }) ?? nodes.first {
            return (active.displayName, latencyText(for: active.latencyMs))
        }
        return ("Official Main Gateway", "Not Probed")
    }

    static func variantSegmentTitle(_ variant: RA2HTGameVariant) -> String {
        switch variant {
        case .all: return "All"
        case .yurisRevenge: return "YR"
        case .classicRA2: return "Classic RA2"
        case .unsupportedMod: return "Mods"
        }
    }

    static func variantDisplayTitle(_ variant: RA2HTGameVariant) -> String {
        switch variant {
        case .all: return "All Variants"
        case .yurisRevenge: return "Yuri's Revenge"
        case .classicRA2: return "Classic RA2"
        case .unsupportedMod: return "Mod (Unsupported)"
        }
    }

    static func categoryDisplayTitle(_ category: RA2HTRoomCategory) -> String {
        switch category {
        case .all: return "All Categories"
        case .pvp: return "PvP"
        case .coop: return "Co-op / Mission"
        case .defense: return "Defense"
        case .casual: return "Casual"
        }
    }

    static func categoryShortTitle(_ category: RA2HTRoomCategory) -> String {
        switch category {
        case .all: return "General"
        case .pvp: return "PvP"
        case .coop: return "Co-op"
        case .defense: return "Defense"
        case .casual: return "Casual"
        }
    }

    static func partitionDisplayTitle(_ partitionId: Int32?) -> String {
        if let pid = partitionId {
            return "Partition #\(pid)"
        }
        return "All Partitions"
    }

    static func roomRowTitle(for room: RA2HTRoomSummary) -> String {
        var suffixes: [String] = []
        if room.isPasswordProtected {
            suffixes.append("(Locked)")
        }
        if room.isClassic1006Style {
            suffixes.append("[1.006]")
        }
        if room.variant == .unsupportedMod {
            suffixes.append("[Unsupported Mod]")
        }
        let base = "#\(room.displayRoomNumber)  \(room.roomName)"
        if suffixes.isEmpty {
            return base
        }
        return base + " " + suffixes.joined(separator: " ")
    }

    static func roomRowSubtitle(for room: RA2HTRoomSummary) -> String {
        let variantLabel = variantDisplayTitle(room.variant)
        let catLabel = categoryShortTitle(room.category)
        if room.shardId > 0 {
            return "Map: \(room.mapName) · \(variantLabel) · \(catLabel) · Partition #\(room.shardId)"
        }
        return "Map: \(room.mapName) · \(variantLabel) · \(catLabel)"
    }

    static func roomRowOccupancy(for room: RA2HTRoomSummary) -> String {
        let state = room.isStarted ? "In Game" : "Waiting"
        return "\(room.currentPlayers)/\(room.maxPlayers) · \(state)"
    }

    static func roomsSectionHeader(for snapshot: RA2HTRoomDirectorySnapshot) -> String {
        let shown = snapshot.rooms.count
        let total = max(shown, snapshot.totalOnlineRoomsCount)
        if snapshot.isFrozen {
            if snapshot.pendingBufferedUpdatesCount > 0 {
                return "ONLINE ROOMS (\(shown) SHOWN · PAUSED: \(snapshot.pendingBufferedUpdatesCount) NEW)"
            }
            return "ONLINE ROOMS (\(shown) SHOWN · LIVE UPDATES PAUSED)"
        }
        return "ONLINE ROOMS (\(shown) SHOWN · \(total) TOTAL)"
    }

    static func presenceTitle(_ presence: RA2HTPresenceState) -> String {
        switch presence {
        case .inLobby: return "In Lobby"
        case .inRoom: return "In Room"
        case .inGame: return "In Game"
        case .away: return "Away"
        case .offline: return "Offline"
        }
    }

    static func friendDisplayName(_ friend: RA2HTFriend) -> String {
        let cleanRemark = friend.remark.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNick = friend.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveNick = cleanNick.isEmpty ? "UID \(friend.uid)" : cleanNick
        if !cleanRemark.isEmpty && cleanRemark != effectiveNick {
            return "\(cleanRemark) (\(effectiveNick))"
        }
        return effectiveNick
    }

    static func friendSubtitle(
        _ friend: RA2HTFriend,
        localPlayerInWaitingRoom: Bool
    ) -> String {
        switch friend.presence {
        case .inLobby:
            return localPlayerInWaitingRoom ? "In Lobby · Tap to Chat or Invite" : "In Lobby"
        case .inRoom:
            if let rid = friend.currentRoomId, rid > 0 {
                return "In Room #\(rid)"
            }
            return "In Room"
        case .inGame:
            return "In Game"
        case .away:
            return "Away"
        case .offline:
            if let last = friend.lastLoginAt {
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyy-MM-dd HH:mm"
                return "Offline · Last seen \(fmt.string(from: last))"
            }
            return "Offline"
        }
    }

    static func partitionFriends(
        _ friends: [RA2HTFriend]
    ) -> (online: [RA2HTFriend], offline: [RA2HTFriend]) {
        var online: [RA2HTFriend] = []
        var offline: [RA2HTFriend] = []
        for f in friends {
            if f.presence == .offline {
                offline.append(f)
            } else {
                online.append(f)
            }
        }
        online.sort { lhs, rhs in
            if lhs.unreadMessageCount != rhs.unreadMessageCount {
                return lhs.unreadMessageCount > rhs.unreadMessageCount
            }
            if lhs.presence.rawValue != rhs.presence.rawValue {
                return lhs.presence.rawValue < rhs.presence.rawValue
            }
            return friendDisplayName(lhs).localizedCaseInsensitiveCompare(friendDisplayName(rhs)) == .orderedAscending
        }
        offline.sort { lhs, rhs in
            if lhs.unreadMessageCount != rhs.unreadMessageCount {
                return lhs.unreadMessageCount > rhs.unreadMessageCount
            }
            return friendDisplayName(lhs).localizedCaseInsensitiveCompare(friendDisplayName(rhs)) == .orderedAscending
        }
        return (online, offline)
    }

    static func socialCounts(
        friends: [RA2HTFriend],
        pendingInvites: [RA2HTRoomInvite]
    ) -> (onlineFriends: Int, unreadMessages: Int, invites: Int, badgeTotal: Int) {
        let online = friends.filter { $0.presence != .offline }.count
        let unread = friends.reduce(0) { $0 + max(0, $1.unreadMessageCount) }
        let inv = pendingInvites.count
        return (online, unread, inv, unread + inv)
    }

    static func socialBarButtonTitle(
        baseTitle: String,
        friends: [RA2HTFriend],
        pendingInvites: [RA2HTRoomInvite]
    ) -> String {
        let counts = socialCounts(friends: friends, pendingInvites: pendingInvites)
        if counts.badgeTotal > 0 {
            return "\(baseTitle) (\(counts.badgeTotal))"
        }
        return baseTitle
    }

    static func socialRowDetail(
        friends: [RA2HTFriend],
        pendingInvites: [RA2HTRoomInvite]
    ) -> String {
        let counts = socialCounts(friends: friends, pendingInvites: pendingInvites)
        var badges: [String] = []
        if counts.unreadMessages > 0 {
            badges.append("\(counts.unreadMessages) Unread")
        }
        if counts.invites > 0 {
            badges.append(counts.invites == 1 ? "1 Invite" : "\(counts.invites) Invites")
        }
        if !badges.isEmpty {
            return badges.joined(separator: " · ")
        }
        if friends.isEmpty {
            return "None"
        }
        return "\(counts.onlineFriends) Online / \(friends.count)"
    }

    // MARK: - Input Validation

    private static let reservedNicknameKeywords = [
        "admin", "administrator", "system", "moderator", "gm", "htplat", "official"
    ]

    static func validateInitialNickname(_ raw: String) -> Result<String, RA2LobbyError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidConfiguration("Enter a display nickname before continuing."))
        }
        guard trimmed.count >= 2 && trimmed.count <= 16 else {
            return .failure(.invalidConfiguration("Nickname must be between 2 and 16 characters."))
        }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) {
            return .failure(.invalidConfiguration("Nickname cannot contain spaces or control characters."))
        }
        let allowedPunctuation = Set<UnicodeScalar>("_=!+-*/".unicodeScalars)
        for scalar in trimmed.unicodeScalars {
            let isAlnum = CharacterSet.alphanumerics.contains(scalar)
            let isAllowedSym = allowedPunctuation.contains(scalar)
            if !isAlnum && !isAllowedSym {
                return .failure(.invalidConfiguration("Nickname may only contain letters, digits, or _ = ! + - * / symbols."))
            }
        }
        let lower = trimmed.lowercased()
        if reservedNicknameKeywords.contains(where: { lower == $0 }) {
            return .failure(.invalidConfiguration("This nickname is reserved by the platform. Choose another nickname."))
        }
        return .success(trimmed)
    }

    static func validateCustomServer(
        id: String = "custom-proxy",
        displayName: String,
        host: String,
        portText: String
    ) -> Result<RA2HTServerNode, RA2LobbyError> {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            return .failure(.invalidEndpoint("Enter a valid server hostname or IPv4 address."))
        }
        if cleanHost.contains("://") || cleanHost.contains("/") || cleanHost.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return .failure(.invalidEndpoint("Enter only the TCP hostname or IP address without scheme or path."))
        }

        let cleanPortText = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePortStr = cleanPortText.isEmpty ? "17411" : cleanPortText
        guard effectivePortStr.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let portInt = Int(effectivePortStr),
              portInt >= 1 && portInt <= 65535
        else {
            return .failure(.invalidEndpoint("TCP port must be an integer between 1 and 65535."))
        }

        let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? "Custom Relay (\(cleanHost))" : cleanName
        return .success(RA2HTServerNode(
            id: id,
            displayName: effectiveName,
            host: cleanHost,
            port: UInt16(portInt),
            latencyMs: nil,
            isCustom: true
        ))
    }

    static func parseRoomNumber(_ raw: String) -> Result<Int32, RA2LobbyError> {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty,
              trimmed.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let number = Int32(trimmed),
              number > 0
        else {
            return .failure(.invalidConfiguration("Enter a positive numeric HTPlatform room number."))
        }
        return .success(number)
    }

    static func unsupportedModAlertMessage(for room: RA2HTRoomSummary) -> String {
        return "Room #\(room.displayRoomNumber) (\"\(room.roomName)\") uses an external Windows DLL modification (Ares or GongHui) that is not supported by the native iPadOS Yuri's Revenge 1.001 AOT engine."
    }

    // MARK: - Friend Room Invite Clean Presentation & Passwordless Join Policy

    struct RoomInviteDisplay: Equatable {
        let roomNumber: Int32
        let senderName: String
        let hallRowTitle: String
        let friendsSheetRowTitle: String
        let detailLine: String?
        let alertTitle: String
        let alertMessage: String
        let hallAcceptActionTitle: String
        let friendsAcceptActionTitle: String
    }

    static func effectiveInviteRoomNumber(
        for invite: RA2HTRoomInvite,
        directoryRooms: [RA2HTRoomSummary] = []
    ) -> Int32 {
        if let matched = matchInviteInDirectory(invite, directoryRooms: directoryRooms),
           matched.displayRoomNumber > 0
        {
            return matched.displayRoomNumber
        }
        if invite.displayRoomNumber > 0 {
            return invite.displayRoomNumber
        }
        return max(1, invite.internalRoomId)
    }

    private static func matchInviteInDirectory(
        _ invite: RA2HTRoomInvite,
        directoryRooms: [RA2HTRoomSummary]
    ) -> RA2HTRoomSummary? {
        if invite.internalRoomId > 0,
           let byInternal = directoryRooms.first(where: { $0.internalRoomId == invite.internalRoomId })
        {
            return byInternal
        }
        if invite.displayRoomNumber > 0,
           let byDisplay = directoryRooms.first(where: { $0.displayRoomNumber == invite.displayRoomNumber })
        {
            return byDisplay
        }
        return nil
    }

    private static let placeholderInviteMapNames: Set<String> = [
        "multiplayer map",
        "unknown",
        "unknown map",
        "private room",
        "invited room",
        "friend invite",
        "friend invitation",
        "room invite",
        "room invitation",
        "online match",
        "online room",
        "n/a",
        "-",
        "none"
    ]

    private static let placeholderInviteModeSummaries: Set<String> = [
        "unknown",
        "private room",
        "invited room",
        "friend invite",
        "friend invitation",
        "room invite",
        "room invitation",
        "online match",
        "online room",
        "multiplayer",
        "htplatform",
        "n/a",
        "-",
        "none"
    ]

    private static func isUnresolvedFortyCharHexMapKey(_ text: String) -> Bool {
        guard text.utf8.count == 40 else { return false }
        return text.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x46)
                || (b >= 0x61 && b <= 0x66)
        }
    }

    private static func isPlaceholderOrUnresolvedInviteMapName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if isUnresolvedFortyCharHexMapKey(trimmed) {
            return true
        }
        return placeholderInviteMapNames.contains(trimmed.lowercased())
    }

    private static func isPlaceholderInviteModeSummary(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return placeholderInviteModeSummaries.contains(trimmed.lowercased())
    }

    static func roomInviteDisplay(
        for invite: RA2HTRoomInvite,
        directoryRooms: [RA2HTRoomSummary] = []
    ) -> RoomInviteDisplay {
        let matchedRoom = matchInviteInDirectory(invite, directoryRooms: directoryRooms)
        let roomNumber = effectiveInviteRoomNumber(for: invite, directoryRooms: directoryRooms)
        let cleanSender = invite.senderNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let senderName: String
        if !cleanSender.isEmpty {
            senderName = cleanSender
        } else if invite.senderUid > 0 {
            senderName = "Friend \(invite.senderUid)"
        } else {
            senderName = "Host"
        }

        let resolvedMapName: String?
        let resolvedModeSummary: String?

        if let room = matchedRoom {
            let dirMap = room.mapName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !isPlaceholderOrUnresolvedInviteMapName(dirMap) {
                resolvedMapName = dirMap
            } else {
                let invMap = invite.mapName.trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedMapName = isPlaceholderOrUnresolvedInviteMapName(invMap) ? nil : invMap
            }
            resolvedModeSummary = "\(variantDisplayTitle(room.variant)) · \(categoryShortTitle(room.category))"
        } else {
            let invMap = invite.mapName.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasKnownMap = !isPlaceholderOrUnresolvedInviteMapName(invMap)
            resolvedMapName = hasKnownMap ? invMap : nil

            let invMode = invite.modeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            if hasKnownMap {
                resolvedModeSummary = isPlaceholderInviteModeSummary(invMode) ? nil : invMode
            } else if invMode.caseInsensitiveCompare("Hall Broadcast Invite") == .orderedSame {
                resolvedModeSummary = invMode
            } else {
                // When a private room is absent from the public directory, omit unverified mode/map placeholders.
                resolvedModeSummary = nil
            }
        }

        let detailLine: String?
        if let map = resolvedMapName {
            if let mode = resolvedModeSummary {
                detailLine = "Map: \(map) · \(mode)"
            } else {
                detailLine = "Map: \(map)"
            }
        } else if let mode = resolvedModeSummary {
            detailLine = mode
        } else {
            detailLine = nil
        }

        let hallRowTitle = "Invite from \(senderName) · Room #\(roomNumber)"
        let friendsSheetRowTitle = "Room #\(roomNumber) · From \(senderName)"
        let alertTitle = "Room Invitation (#\(roomNumber))"
        let baseMessage = "\(senderName) invited you to join Room #\(roomNumber)."
        let alertMessage = detailLine.map { "\(baseMessage)\n\($0)" } ?? baseMessage

        return RoomInviteDisplay(
            roomNumber: roomNumber,
            senderName: senderName,
            hallRowTitle: hallRowTitle,
            friendsSheetRowTitle: friendsSheetRowTitle,
            detailLine: detailLine,
            alertTitle: alertTitle,
            alertMessage: alertMessage,
            hallAcceptActionTitle: "Join Room #\(roomNumber)",
            friendsAcceptActionTitle: "Accept & Join"
        )
    }

    static func shouldFallbackToPasswordPromptOnInviteFailure(
        error: RA2LobbyError,
        explicitPassword: String?,
        connectionPhase: RA2HTConnectionPhase
    ) -> Bool {
        guard explicitPassword == nil,
              case .unauthorized = error,
              case .authenticated = connectionPhase
        else {
            return false
        }
        return true
    }

    static func inviteJoinFailureMessage(
        for error: RA2LobbyError,
        roomNumber: Int32,
        connectionPhase: RA2HTConnectionPhase
    ) -> String {
        if case .unauthorized = error,
           case .authenticated = connectionPhase
        {
            return "Incorrect password for Room #\(roomNumber)."
        }
        return error.localizedDescription
    }
}

// MARK: - Unified Lobby & Room App Version Display Helper

enum RA2LobbyAppVersion {
    static var displayString: String {
        RA2AppVersionInfo.formattedTableFooterText()
    }

    static func displayString(
        from infoDictionary: [String: Any]?
    ) -> String {
        RA2AppVersionInfo.formattedTableFooterText(from: infoDictionary)
    }

    static func networkAndStatusFooterText(
        guidanceText: String,
        versionDisplayString: String = displayString
    ) -> String {
        let cleanGuidance = guidanceText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVersion = versionDisplayString.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanGuidance.isEmpty {
            return cleanVersion
        }
        if cleanVersion.isEmpty {
            return cleanGuidance
        }
        return "\(cleanGuidance)\n\(cleanVersion)"
    }
}

// MARK: - Pure-English Room Announcement, Room Chat & Guest Ready Presentation Policy

enum RA2RoomChatPresentation {
    enum GuestSlotStatusTone: String, Equatable {
        case notReady
        case ready
        case updating
    }

    struct GuestReadyControlState: Equatable {
        let isLocalGuestInWaitingRoom: Bool
        let isReady: Bool
        let nextTargetReady: Bool
        let navBarTitle: String
        let navBarUsesDoneStyle: Bool
        let slotStatusTitle: String?
        let slotStatusTone: GuestSlotStatusTone?
        let isEnabled: Bool
    }

    static func normalizedAnnouncement(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        let normalizedNewlines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedNewlines.isEmpty ? nil : normalizedNewlines
    }

    static func displayAnnouncementText(_ raw: String?) -> (text: String, isPlaceholder: Bool) {
        if let cleaned = normalizedAnnouncement(raw) {
            return (cleaned, false)
        }
        return ("No room announcement.", true)
    }

    static func compactAnnouncementSingleLine(_ raw: String?, maxCharacters: Int = 72) -> String? {
        guard let cleaned = normalizedAnnouncement(raw) else { return nil }
        let singleLine = cleaned
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        guard !singleLine.isEmpty else { return nil }
        if singleLine.count <= max(16, maxCharacters) {
            return singleLine
        }
        return String(singleLine.prefix(max(16, maxCharacters))) + "..."
    }

    static func roomChatSectionHeader(messageCount: Int) -> String {
        "ROOM CHAT (\(max(0, messageCount)))"
    }

    static func compactChatSegmentTitle(totalCount: Int, unreadCount: Int) -> String {
        if unreadCount > 0 {
            return "Room Chat (\(unreadCount) New)"
        }
        if totalCount > 0 {
            return "Room Chat (\(totalCount))"
        }
        return "Room Chat"
    }

    static func validateOutgoingChatDraft(_ raw: String) -> String? {
        let sanitized = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? nil : sanitized
    }

    static func formatChatMessageHeader(
        _ message: RA2RoomChatMessage,
        timeZone: TimeZone? = nil
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if let tz = timeZone {
            formatter.timeZone = tz
        }
        formatter.dateFormat = "HH:mm:ss"
        let timeText = formatter.string(from: message.sentAt)
        let cleanSender = message.senderName.trimmingCharacters(in: .whitespacesAndNewlines)

        if message.isSystem {
            if cleanSender.isEmpty || cleanSender.caseInsensitiveCompare("System") == .orderedSame {
                return "System · \(timeText)"
            }
            return "System (\(cleanSender)) · \(timeText)"
        }
        let effectiveSender = cleanSender.isEmpty ? "Player" : cleanSender
        return "\(effectiveSender) · \(timeText)"
    }

    static func resolveGuestReadyControlState(
        snapshot: RA2RoomStateSnapshot,
        localClientId: String,
        authenticatedHTUid: Int32?,
        isHost: Bool,
        isSubmitting: Bool
    ) -> GuestReadyControlState {
        let isReady: Bool
        if snapshot.isDirectBridgeMode {
            isReady = snapshot.slots.first?.ready ?? false
        } else {
            isReady = snapshot.slots.first(where: {
                snapshot.matchesLocalHumanSlot(
                    $0,
                    localClientId: localClientId,
                    authenticatedHTUid: authenticatedHTUid
                )
            })?.ready ?? false
        }

        let isWaitingGuest = !isHost && (snapshot.status == .waiting)
        let navTitle: String
        let navUsesDoneStyle: Bool
        if isSubmitting {
            navTitle = "Updating..."
            navUsesDoneStyle = false
        } else if isReady {
            navTitle = "Cancel Ready"
            navUsesDoneStyle = false
        } else {
            navTitle = "Set Ready"
            navUsesDoneStyle = true
        }

        let slotTitle: String?
        let slotTone: GuestSlotStatusTone?
        if !isWaitingGuest {
            slotTitle = nil
            slotTone = nil
        } else if isSubmitting {
            slotTitle = "Updating..."
            slotTone = .updating
        } else if isReady {
            slotTitle = "Ready"
            slotTone = .ready
        } else {
            slotTitle = "Not Ready"
            slotTone = .notReady
        }

        return GuestReadyControlState(
            isLocalGuestInWaitingRoom: isWaitingGuest,
            isReady: isReady,
            nextTargetReady: !isReady,
            navBarTitle: navTitle,
            navBarUsesDoneStyle: navUsesDoneStyle,
            slotStatusTitle: slotTitle,
            slotStatusTone: slotTone,
            isEnabled: isWaitingGuest && !isSubmitting
        )
    }
}

// MARK: - Anti-Jitter Scroll & Search Freeze Gate for UITableView

final class RA2HTPlatformScrollFreezeController {
    enum SnapshotUpdateStrategy: Equatable {
        /// Scroll view is actively dragging or decelerating; defer UI mutation until scroll settles.
        case deferWhileScrolling
        /// Composite room IDs and ordering are unchanged; update visible cells in place without reloading sections.
        case updateVisibleCellsInPlace(RA2HTRoomDirectorySnapshot)
        /// Room count or ordering changed while stationary; reload the room section cleanly.
        case reloadSection(RA2HTRoomDirectorySnapshot)
    }

    private(set) var isScrolling = false
    private(set) var isSearching = false
    private(set) var displayedSnapshot: RA2HTRoomDirectorySnapshot
    private var deferredSnapshotWhileScrolling: RA2HTRoomDirectorySnapshot?
    private var appliedFrozenFlag = false

    init(initialSnapshot: RA2HTRoomDirectorySnapshot) {
        self.displayedSnapshot = initialSnapshot
    }

    var shouldFreezeAdapterDirectory: Bool {
        isScrolling || isSearching
    }

    func beginScrolling(service: RA2HTPlatformLobbyService?) {
        isScrolling = true
        syncFreezeToService(service)
    }

    @discardableResult
    func endScrolling(service: RA2HTPlatformLobbyService?) -> SnapshotUpdateStrategy? {
        guard isScrolling else { return nil }
        isScrolling = false
        syncFreezeToService(service)
        if let pending = deferredSnapshotWhileScrolling {
            deferredSnapshotWhileScrolling = nil
            return classifyAndApply(pending)
        }
        if let service = service, service.roomDirectorySnapshot != displayedSnapshot {
            return classifyAndApply(service.roomDirectorySnapshot)
        }
        return nil
    }

    func setSearchEditing(_ active: Bool, service: RA2HTPlatformLobbyService?) {
        guard isSearching != active else { return }
        isSearching = active
        syncFreezeToService(service)
    }

    func forceUnfreezeForExplicitRefresh(service: RA2HTPlatformLobbyService?) {
        isScrolling = false
        deferredSnapshotWhileScrolling = nil
        appliedFrozenFlag = false
        service?.setRoomDirectoryFrozen(false)
    }

    func receiveSnapshot(_ incoming: RA2HTRoomDirectorySnapshot) -> SnapshotUpdateStrategy {
        if isScrolling {
            deferredSnapshotWhileScrolling = incoming
            return .deferWhileScrolling
        }
        return classifyAndApply(incoming)
    }

    func reset(with snapshot: RA2HTRoomDirectorySnapshot) {
        isScrolling = false
        isSearching = false
        appliedFrozenFlag = false
        deferredSnapshotWhileScrolling = nil
        displayedSnapshot = snapshot
    }

    private func syncFreezeToService(_ service: RA2HTPlatformLobbyService?) {
        let wanted = shouldFreezeAdapterDirectory
        if appliedFrozenFlag != wanted {
            appliedFrozenFlag = wanted
            service?.setRoomDirectoryFrozen(wanted)
        }
    }

    private func classifyAndApply(_ next: RA2HTRoomDirectorySnapshot) -> SnapshotUpdateStrategy {
        let oldIds = displayedSnapshot.rooms.map { $0.id }
        let newIds = next.rooms.map { $0.id }
        displayedSnapshot = next
        if !oldIds.isEmpty && oldIds == newIds {
            return .updateVisibleCellsInPlace(next)
        }
        return .reloadSection(next)
    }
}

// MARK: - Multicast Observer Hub over RA2HTPlatformLobbyService Callbacks

final class RA2HTPlatformEventHub {
    struct Listener {
        var onConnectionPhaseChanged: ((RA2HTConnectionPhase) -> Void)? = nil
        var onServerNodesChanged: (([RA2HTServerNode], String) -> Void)? = nil
        var onRoomDirectoryChanged: ((RA2HTRoomDirectorySnapshot) -> Void)? = nil
        var onFriendsChanged: (([RA2HTFriend]) -> Void)? = nil
        var onChatThreadUpdated: ((Int32, [RA2HTChatMessage]) -> Void)? = nil
        var onRoomInviteReceived: ((RA2HTRoomInvite) -> Void)? = nil
    }

    private weak var boundService: AnyObject?
    private var listeners: [UUID: Listener] = [:]

    func attach(to service: RA2HTPlatformLobbyService) {
        guard boundService !== (service as AnyObject) else { return }
        boundService = service as AnyObject

        service.onConnectionPhaseChanged = { [weak self] phase in
            self?.broadcast { $0.onConnectionPhaseChanged?(phase) }
        }
        service.onServerNodesChanged = { [weak self] nodes, activeId in
            self?.broadcast { $0.onServerNodesChanged?(nodes, activeId) }
        }
        service.onRoomDirectoryChanged = { [weak self] snapshot in
            self?.broadcast { $0.onRoomDirectoryChanged?(snapshot) }
        }
        service.onFriendsChanged = { [weak self] friends in
            self?.broadcast { $0.onFriendsChanged?(friends) }
        }
        service.onChatThreadUpdated = { [weak self] uid, messages in
            self?.broadcast { $0.onChatThreadUpdated?(uid, messages) }
        }
        service.onRoomInviteReceived = { [weak self] invite in
            self?.broadcast { $0.onRoomInviteReceived?(invite) }
        }
    }

    @discardableResult
    func addListener(_ listener: Listener) -> UUID {
        let token = UUID()
        listeners[token] = listener
        return token
    }

    func removeListener(_ token: UUID?) {
        guard let token = token else { return }
        listeners.removeValue(forKey: token)
    }

    private func broadcast(_ invoke: @escaping (Listener) -> Void) {
        let block = { [weak self] in
            guard let self = self else { return }
            let snapshot = Array(self.listeners.values)
            for item in snapshot {
                invoke(item)
            }
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - Deterministic Pure-Foundation Fallback & Simulation Implementation of RA2HTPlatformLobbyService

/// Default pure-Foundation implementation of `RA2HTPlatformLobbyService` registered when no external
/// wire adapter is injected into `RA2LobbyAdapterRegistry`, and used as a deterministic offline
/// harness in `test_ipad_lobby.swift` (`enableOfflineSimulation = true`).
final class RA2HTPlatformFallbackLobbyService: RA2HTPlatformLobbyService {
    struct StoredRoomRecord {
        var summary: RA2HTRoomSummary
        let firstSeenSequence: UInt64
        var password: String
    }

    let descriptor = RA2LobbyAdapterDescriptor(
        id: "htplatform",
        displayName: "HTPlatform",
        subtitle: "HTPlatform Native Online Lobby",
        isAvailable: true,
        supportsHosting: true,
        supportsDiscovery: true,
        supportsDirectJoin: true
    )

    let clientId: String
    private let enableOfflineSimulation: Bool

    private(set) var connectionPhase: RA2HTConnectionPhase = .disconnected(reason: nil)
    private(set) var serverNodes: [RA2HTServerNode]
    private(set) var activeServerId: String = "official-main"
    private(set) var roomQuery: RA2HTRoomQuery = RA2HTRoomQuery()
    private(set) var roomDirectorySnapshot: RA2HTRoomDirectorySnapshot
    private(set) var friends: [RA2HTFriend] = []
    private(set) var pendingInvites: [RA2HTRoomInvite] = []

    private(set) var isHosting: Bool = false
    private(set) var currentRoomSnapshot: RA2RoomStateSnapshot? = nil
    var isInRoom: Bool { currentRoomSnapshot != nil }

    var onDiscoveredRoomsChanged: (([RA2DiscoveredRoom]) -> Void)?
    var onRoomStateChanged: ((RA2RoomStateSnapshot?) -> Void)?
    var onRoomError: ((String) -> Void)?
    var onMatchLaunch: ((RA2LobbyLaunchContext) -> Void)?

    var onConnectionPhaseChanged: ((RA2HTConnectionPhase) -> Void)?
    var onServerNodesChanged: (([RA2HTServerNode], String) -> Void)?
    var onRoomDirectoryChanged: ((RA2HTRoomDirectorySnapshot) -> Void)?
    var onFriendsChanged: (([RA2HTFriend]) -> Void)?
    var onChatThreadUpdated: ((Int32, [RA2HTChatMessage]) -> Void)?
    var onRoomInviteReceived: ((RA2HTRoomInvite) -> Void)?

    private var shardDTimeByPartition: [Int32: Int64] = [:]
    private var liveStoreByKey: [String: StoredRoomRecord] = [:]
    private var frozenBaseStoreByKey: [String: StoredRoomRecord]? = nil
    private var fakeToInternalRoomId: [Int32: Int32] = [:]
    private var nextSeenSequence: UInt64 = 1
    private var snapshotRevision: UInt64 = 0
    private var isDirectoryFrozen = false
    private var bufferedUpdatesWhileFrozen = 0
    private var nextSyntheticRoomNumber: Int32 = 8100
    private var chatThreadsByUid: [Int32: [RA2HTChatMessage]] = [:]
    private var storedSavedCredentials: RA2HTCredentials? = nil
    private var simulatedPrivateRoomsByInternalId: [Int32: StoredRoomRecord] = [:]
    private var invitePasswordHintsById: [String: String] = [:]
    var simulatedNextSetReadyError: RA2LobbyError? = nil

    init(clientId: String, enableOfflineSimulation: Bool = false) {
        self.clientId = clientId
        self.enableOfflineSimulation = enableOfflineSimulation
        self.serverNodes = [
            RA2HTServerNode(
                id: "official-main",
                displayName: "Official Main Gateway",
                host: "svr.htplat.com",
                port: 17411,
                latencyMs: nil,
                isCustom: false
            ),
            RA2HTServerNode(
                id: "direct-cn-1",
                displayName: "Direct Line 1",
                host: "8.140.28.142",
                port: 17411,
                latencyMs: nil,
                isCustom: false
            ),
            RA2HTServerNode(
                id: "direct-cn-2",
                displayName: "Direct Line 2",
                host: "39.107.112.123",
                port: 17411,
                latencyMs: nil,
                isCustom: false
            )
        ]
        self.roomDirectorySnapshot = RA2HTRoomDirectorySnapshot(
            revision: 0,
            rooms: [],
            totalOnlineRoomsCount: 0,
            availablePartitions: [],
            isFrozen: false,
            pendingBufferedUpdatesCount: 0,
            updatedAt: Date()
        )
    }

    // MARK: - RA2LobbyProtocolAdapter

    func startDiscovery() {
        emitOnMain { [weak self] in
            guard let self = self else { return }
            self.onRoomDirectoryChanged?(self.roomDirectorySnapshot)
        }
    }

    func refreshDiscovery() {
        if isDirectoryFrozen {
            setRoomDirectoryFrozen(false)
        } else {
            rebuildAndEmitDirectorySnapshot()
        }
    }

    func stopDiscovery() {}

    func createRoom(
        _ params: RA2LobbyCreateRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        guard case .authenticated(let profile) = connectionPhase,
              !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            emitOnMain {
                completion(.failure(.unauthorized))
            }
            return
        }

        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }

        let roomNo = nextSyntheticRoomNumber
        nextSyntheticRoomNumber += 1
        let cleanTitle = params.roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleanTitle.isEmpty ? "\(profile.nickname)'s Room" : cleanTitle

        var slots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        slots[0] = RA2RoomSlot(
            slot: 1,
            kind: .human,
            clientId: clientId,
            playerId: "\(profile.uid)",
            name: profile.nickname,
            platform: "ipad",
            isHost: true,
            ready: true,
            autoReady: false,
            online: true,
            difficulty: nil,
            side: 1,
            color: 1,
            pos: "",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: "dotted"
        )

        let snap = RA2RoomStateSnapshot(
            rev: 1,
            roomId: "\(roomNo)",
            roomName: title,
            hostName: profile.nickname,
            hostClientId: clientId,
            status: .waiting,
            networkMode: .tunnel,
            detectedLanIP: "",
            availableLanIPs: [],
            tunnelIP: "",
            httpPort: 17411,
            udpPort: 50000,
            useHTTPS: false,
            requiresToken: !params.token.isEmpty,
            maps: [
                RA2LobbyMapItem(id: "XMP03T4.map", label: "Tour of Egypt", minPlayers: 2, maxPlayers: 4),
                RA2LobbyMapItem(id: "XMP08T2.map", label: "The Alamo", minPlayers: 2, maxPlayers: 2)
            ],
            settings: RA2RoomMatchSettings(mapName: "XMP03T4.map"),
            slots: slots,
            pendingLaunchForClient: false,
            serverHostAddress: activeServerHost
        )
        isHosting = true
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
            completion(.success(snap))
        }
    }

    func joinRoom(
        _ params: RA2LobbyJoinRoomParams,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        switch RA2HTPlatformPresentation.parseRoomNumber(params.host) {
        case .success(let number):
            joinRoomByNumber(number, password: params.token.isEmpty ? nil : params.token, completion: completion)
        case .failure(let err):
            emitOnMain { completion(.failure(err)) }
        }
    }

    func updateRoom(
        _ mutation: RA2LobbyRoomUpdateMutation,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        guard var snap = currentRoomSnapshot else {
            emitOnMain { completion(.failure(.invalidConfiguration("Not currently inside a room."))) }
            return
        }
        snap.rev += 1
        if let name = mutation.roomName { snap.roomName = name }
        if let settings = mutation.settings { snap.settings = settings }
        if let slots = mutation.slots, slots.count == 8 { snap.slots = slots }
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
            completion(.success(snap))
        }
    }

    func setReady(
        _ ready: Bool,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        guard var snap = currentRoomSnapshot else {
            emitOnMain { completion(.failure(.invalidConfiguration("Not currently inside a room."))) }
            return
        }
        if let injectedError = simulatedNextSetReadyError {
            simulatedNextSetReadyError = nil
            emitOnMain { [weak self] in
                completion(.failure(injectedError))
                self?.onRoomError?(injectedError.localizedDescription)
            }
            return
        }
        let authUid: Int32?
        if case .authenticated(let profile) = connectionPhase {
            authUid = profile.uid
        } else {
            authUid = nil
        }
        snap.rev += 1
        var matchedAny = false
        for idx in snap.slots.indices where snap.matchesLocalHumanSlot(
            snap.slots[idx],
            localClientId: clientId,
            authenticatedHTUid: authUid
        ) {
            snap.slots[idx].ready = snap.slots[idx].isHost ? true : ready
            matchedAny = true
        }
        if !matchedAny {
            for idx in snap.slots.indices where snap.slots[idx].kind == .human && !snap.slots[idx].isHost {
                if snap.slots[idx].clientId == clientId {
                    snap.slots[idx].ready = ready
                }
            }
        }
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
            completion(.success(snap))
        }
    }

    func sendRoomChatMessage(
        _ text: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        guard let validText = RA2RoomChatPresentation.validateOutgoingChatDraft(text) else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Enter a room chat message before sending.")))
            }
            return
        }
        guard var snap = currentRoomSnapshot else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Not currently inside a room.")))
            }
            return
        }
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }

        let senderName: String
        if case .authenticated(let profile) = connectionPhase,
           !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            senderName = profile.nickname
        } else if let mySlot = snap.slots.first(where: { $0.kind == .human && $0.clientId == clientId }),
                  let slotName = mySlot.name,
                  !slotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            senderName = slotName
        } else {
            senderName = "Player"
        }

        let msg = RA2RoomChatMessage(
            id: "room-out-\(UUID().uuidString)",
            senderName: senderName,
            text: validText,
            sentAt: Date(),
            isSystem: false
        )
        snap.rev += 1
        snap.roomChatMessages.append(msg)
        if snap.roomChatMessages.count > 200 {
            snap.roomChatMessages.removeFirst(snap.roomChatMessages.count - 200)
        }
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
            completion(.success(()))
        }
    }

    func simulateRoomAnnouncement(_ announcement: String?) {
        guard var snap = currentRoomSnapshot else { return }
        snap.rev += 1
        snap.roomAnnouncement = RA2RoomChatPresentation.normalizedAnnouncement(announcement)
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
        }
    }

    func receiveSimulatedRoomChatMessage(
        senderName: String,
        text: String,
        isSystem: Bool = false,
        sentAt: Date = Date()
    ) {
        guard var snap = currentRoomSnapshot,
              let validText = RA2RoomChatPresentation.validateOutgoingChatDraft(text)
        else {
            return
        }
        let msg = RA2RoomChatMessage(
            id: "room-in-\(UUID().uuidString)",
            senderName: senderName,
            text: validText,
            sentAt: sentAt,
            isSystem: isSystem
        )
        snap.rev += 1
        snap.roomChatMessages.append(msg)
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
        }
    }

    func startMatch(completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        guard let snap = currentRoomSnapshot else {
            emitOnMain { completion(.failure(.invalidConfiguration("Not currently inside a room."))) }
            return
        }
        guard snap.allGuestsReady else {
            let waitingList = snap.unreadyHumanGuestNames.joined(separator: ", ")
            emitOnMain {
                completion(.failure(.notReady("Waiting for players to mark Ready: \(waitingList)")))
            }
            return
        }
        guard snap.participantCount >= 2 else {
            emitOnMain {
                completion(.failure(.notReady("At least 2 players or AI opponents are required to start a match.")))
            }
            return
        }
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }
        emitOnMain { completion(.success(())) }
    }

    func reportMatchDone(jobId: String, exitCode: Int32, completion: @escaping (Bool) -> Void) {
        _ = jobId
        _ = exitCode
        if var snap = currentRoomSnapshot {
            snap.rev += 1
            snap.status = .waiting
            currentRoomSnapshot = snap
            emitOnMain { [weak self] in
                self?.onRoomStateChanged?(snap)
                completion(true)
            }
        } else {
            emitOnMain { completion(true) }
        }
    }

    func loadMapPreview(
        mapName: String,
        allowRemoteFallback: Bool,
        completion: @escaping (RA2DecodedMapPreview?) -> Void
    ) {
        _ = mapName
        _ = allowRemoteFallback
        emitOnMain { completion(nil) }
    }

    func leaveOrCloseRoom(completion: (() -> Void)?) {
        isHosting = false
        currentRoomSnapshot = nil
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(nil)
            completion?()
        }
    }

    // MARK: - 1. Account & Session

    func seedSavedCredentialsForSimulation(_ credentials: RA2HTCredentials?) {
        storedSavedCredentials = credentials
    }

    func readSavedCredentials() -> RA2HTCredentials? {
        storedSavedCredentials
    }

    func login(
        with credentials: RA2HTCredentials,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    ) {
        let user = credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = credentials.password
        guard !user.isEmpty, !pass.isEmpty else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Enter both your HTPlatform username and password.")))
            }
            return
        }

        guard enableOfflineSimulation else {
            let hostLabel = activeServerHost
            setConnectionPhase(.disconnected(reason: "HTPlatform wire adapter not attached (\(hostLabel))."))
            emitOnMain {
                completion(.failure(.adapterUnavailable(
                    "HTPlatform live TCP transport (\(hostLabel):17411) is not attached in this standalone UI build."
                )))
            }
            return
        }

        setConnectionPhase(.authenticating(serverId: activeServerId))
        if pass == "wrong" {
            setConnectionPhase(.connectedUnauthenticated(serverId: activeServerId, pingMs: 24))
            emitOnMain {
                completion(.failure(.unauthorized))
            }
            return
        }

        if credentials.rememberInKeychain {
            storedSavedCredentials = RA2HTCredentials(
                username: user,
                password: pass,
                verificationCode: nil,
                rememberInKeychain: true
            )
        } else {
            storedSavedCredentials = nil
        }

        if user.lowercased().hasPrefix("newuser") {
            let newUid: Int32 = 90001
            setConnectionPhase(.nicknameSetupRequired(uid: newUid))
            let emptyProfile = RA2HTUserProfile(
                uid: newUid,
                nickname: "",
                experience: 0,
                vipExpiresAt: nil,
                svipExpiresAt: nil,
                avatarId: 1,
                titleId: 0,
                isMuted: false,
                warningBanner: nil
            )
            emitOnMain {
                completion(.success(emptyProfile))
            }
            return
        }

        let profile = RA2HTUserProfile(
            uid: 10240,
            nickname: user,
            experience: 1850,
            vipExpiresAt: Date().addingTimeInterval(86_400 * 30),
            svipExpiresAt: nil,
            avatarId: 2,
            titleId: 1,
            isMuted: false,
            warningBanner: nil
        )
        setConnectionPhase(.authenticated(profile))
        emitOnMain {
            completion(.success(profile))
        }
    }

    func submitInitialNickname(
        _ nickname: String,
        completion: @escaping (Result<RA2HTUserProfile, RA2LobbyError>) -> Void
    ) {
        switch RA2HTPlatformPresentation.validateInitialNickname(nickname) {
        case .failure(let err):
            emitOnMain { completion(.failure(err)) }
        case .success(let validNick):
            let uid: Int32
            switch connectionPhase {
            case .nicknameSetupRequired(let u):
                uid = u
            case .authenticated(let p):
                uid = p.uid
            default:
                emitOnMain { completion(.failure(.unauthorized)) }
                return
            }
            let profile = RA2HTUserProfile(
                uid: uid,
                nickname: validNick,
                experience: 100,
                vipExpiresAt: nil,
                svipExpiresAt: nil,
                avatarId: 1,
                titleId: 0,
                isMuted: false,
                warningBanner: nil
            )
            setConnectionPhase(.authenticated(profile))
            emitOnMain { completion(.success(profile)) }
        }
    }

    func logout(completion: (() -> Void)?) {
        isHosting = false
        currentRoomSnapshot = nil
        isDirectoryFrozen = false
        bufferedUpdatesWhileFrozen = 0
        frozenBaseStoreByKey = nil
        liveStoreByKey.removeAll()
        shardDTimeByPartition.removeAll()
        fakeToInternalRoomId.removeAll()
        friends.removeAll()
        pendingInvites.removeAll()
        invitePasswordHintsById.removeAll()
        simulatedPrivateRoomsByInternalId.removeAll()
        chatThreadsByUid.removeAll()
        setConnectionPhase(.disconnected(reason: nil))
        rebuildAndEmitDirectorySnapshot()
        emitOnMain { [weak self] in
            guard let self = self else { return }
            self.onFriendsChanged?(self.friends)
            self.onRoomStateChanged?(nil)
            completion?()
        }
    }

    // MARK: - 2. Multi-Server Discovery & Switching

    func probeServerLatencies() {
        for idx in serverNodes.indices {
            if enableOfflineSimulation {
                serverNodes[idx].latencyMs = serverNodes[idx].isCustom ? 38 : (22 + idx * 9)
            }
        }
        let nodesCopy = serverNodes
        let activeCopy = activeServerId
        emitOnMain { [weak self] in
            self?.onServerNodesChanged?(nodesCopy, activeCopy)
        }
    }

    func switchServer(
        serverId: String,
        completion: @escaping (Result<RA2HTServerNode, RA2LobbyError>) -> Void
    ) {
        guard !isInRoom else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Leave your current room before switching lobby gateways.")))
            }
            return
        }
        guard let target = serverNodes.first(where: { $0.id == serverId }) else {
            emitOnMain {
                completion(.failure(.invalidEndpoint("Unknown HTPlatform gateway server: \(serverId)")))
            }
            return
        }
        if activeServerId != serverId {
            activeServerId = serverId
            liveStoreByKey.removeAll()
            frozenBaseStoreByKey = nil
            shardDTimeByPartition.removeAll()
            fakeToInternalRoomId.removeAll()
            bufferedUpdatesWhileFrozen = 0
            rebuildAndEmitDirectorySnapshot()
        }
        let nodesCopy = serverNodes
        emitOnMain { [weak self] in
            self?.onServerNodesChanged?(nodesCopy, serverId)
            completion(.success(target))
        }
    }

    func upsertCustomServer(_ node: RA2HTServerNode) {
        if let idx = serverNodes.firstIndex(where: { $0.id == node.id }) {
            serverNodes[idx] = node
        } else {
            serverNodes.append(node)
        }
        let nodesCopy = serverNodes
        let activeCopy = activeServerId
        emitOnMain { [weak self] in
            self?.onServerNodesChanged?(nodesCopy, activeCopy)
        }
    }

    // MARK: - 3. Massive Room Directory & Direct Room-Number Join

    func updateRoomQuery(_ query: RA2HTRoomQuery) {
        roomQuery = query
        rebuildAndEmitDirectorySnapshot()
    }

    func setRoomDirectoryFrozen(_ frozen: Bool) {
        guard isDirectoryFrozen != frozen else { return }
        isDirectoryFrozen = frozen
        if frozen {
            frozenBaseStoreByKey = liveStoreByKey
            bufferedUpdatesWhileFrozen = 0
            rebuildAndEmitDirectorySnapshot()
        } else {
            frozenBaseStoreByKey = nil
            bufferedUpdatesWhileFrozen = 0
            rebuildAndEmitDirectorySnapshot()
        }
    }

    /// Deterministic shard ingestion entry point matching `mtype = 304` (`r2g_roomlist`) semantics
    /// (monotonic `dtime` guard per `roomsvrid`, stable `firstSeenSequence`, freeze buffer).
    func ingestRoomShardSnapshot(
        shardId: Int32,
        dtime: Int64,
        rooms: [RA2HTRoomSummary],
        passwordsByInternalId: [Int32: String] = [:]
    ) {
        if dtime > 0, let prevDTime = shardDTimeByPartition[shardId], dtime < prevDTime {
            return
        }
        if dtime > 0 {
            shardDTimeByPartition[shardId] = dtime
        }

        let incomingKeys = Set(rooms.map { $0.id })
        for (existingKey, record) in liveStoreByKey where record.summary.shardId == shardId {
            if !incomingKeys.contains(existingKey) {
                fakeToInternalRoomId.removeValue(forKey: record.summary.displayRoomNumber)
                liveStoreByKey.removeValue(forKey: existingKey)
            }
        }

        for item in rooms {
            let key = item.id
            let pwd = passwordsByInternalId[item.internalRoomId] ?? liveStoreByKey[key]?.password ?? ""
            if var existing = liveStoreByKey[key] {
                existing.summary = item
                existing.password = pwd
                liveStoreByKey[key] = existing
            } else {
                let seq = nextSeenSequence
                nextSeenSequence += 1
                liveStoreByKey[key] = StoredRoomRecord(
                    summary: item,
                    firstSeenSequence: seq,
                    password: pwd
                )
            }
            fakeToInternalRoomId[item.displayRoomNumber] = item.internalRoomId
        }

        if isDirectoryFrozen {
            bufferedUpdatesWhileFrozen += 1
        }
        rebuildAndEmitDirectorySnapshot()
    }

    func joinRoomByNumber(
        _ roomNumber: Int32,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        guard roomNumber > 0 else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Enter a positive numeric room number.")))
            }
            return
        }
        guard case .authenticated(let profile) = connectionPhase,
              !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            emitOnMain {
                completion(.failure(.unauthorized))
            }
            return
        }

        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }

        let resolvedInternalId = fakeToInternalRoomId[roomNumber] ?? roomNumber
        let matchedRecord = liveStoreByKey.values.first {
            $0.summary.internalRoomId == resolvedInternalId || $0.summary.displayRoomNumber == roomNumber
        }

        if let record = matchedRecord {
            if record.summary.variant == .unsupportedMod {
                emitOnMain {
                    completion(.failure(.invalidConfiguration(
                        RA2HTPlatformPresentation.unsupportedModAlertMessage(for: record.summary)
                    )))
                }
                return
            }
            if record.summary.isStarted {
                emitOnMain {
                    completion(.failure(.notReady("Room #\(record.summary.displayRoomNumber) has already started a match.")))
                }
                return
            }
            if record.summary.currentPlayers >= record.summary.maxPlayers {
                emitOnMain {
                    completion(.failure(.roomFull))
                }
                return
            }
            if record.summary.isPasswordProtected {
                let supplied = password ?? ""
                if !record.password.isEmpty && supplied != record.password {
                    emitOnMain {
                        completion(.failure(.invalidConfiguration("Incorrect password for Room #\(record.summary.displayRoomNumber).")))
                    }
                    return
                }
            }
        }

        let roomSummary = matchedRecord?.summary
        let displayNo = roomSummary?.displayRoomNumber ?? roomNumber
        let roomTitle = roomSummary?.roomName ?? "HTPlatform Room #\(displayNo)"
        let mapTitle = roomSummary?.mapName ?? "Tour of Egypt"

        var slots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
        slots[0] = RA2RoomSlot(
            slot: 1,
            kind: .human,
            clientId: "ht-host-\(resolvedInternalId)",
            playerId: "10001",
            name: "RoomHost",
            platform: "win",
            isHost: true,
            ready: true,
            autoReady: false,
            online: true,
            difficulty: nil,
            side: 1,
            color: 1,
            pos: "0",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: "uint32"
        )
        slots[1] = RA2RoomSlot(
            slot: 2,
            kind: .human,
            clientId: clientId,
            playerId: "\(profile.uid)",
            name: profile.nickname,
            platform: "ipad",
            isHost: false,
            ready: false,
            autoReady: false,
            online: true,
            difficulty: nil,
            side: 8,
            color: 2,
            pos: "",
            team: 0,
            lanIP: nil,
            tunnelIPFormat: "dotted"
        )

        var settings = RA2RoomMatchSettings(mapName: mapTitle)
        if roomSummary?.variant == .classicRA2 {
            settings.rules.ra2Mode = true
        }

        let snap = RA2RoomStateSnapshot(
            rev: 1,
            roomId: "\(displayNo)",
            roomName: roomTitle,
            hostName: "RoomHost",
            hostClientId: "ht-host-\(resolvedInternalId)",
            status: .waiting,
            networkMode: .tunnel,
            detectedLanIP: "",
            availableLanIPs: [],
            tunnelIP: "",
            httpPort: 17411,
            udpPort: 50000,
            useHTTPS: false,
            requiresToken: roomSummary?.isPasswordProtected ?? false,
            maps: [RA2LobbyMapItem(id: mapTitle, label: mapTitle, minPlayers: 2, maxPlayers: roomSummary?.maxPlayers ?? 8)],
            settings: settings,
            slots: slots,
            pendingLaunchForClient: false,
            serverHostAddress: activeServerHost
        )
        isHosting = false
        currentRoomSnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomStateChanged?(snap)
            completion(.success(snap))
        }
    }

    // MARK: - 4. Friends, Private Chat & Room Invites

    func seedFriendsForSimulation(_ roster: [RA2HTFriend]) {
        friends = roster
        emitOnMain { [weak self] in
            guard let self = self else { return }
            self.onFriendsChanged?(self.friends)
        }
    }

    func receiveSimulatedPrivateMessage(fromUid uid: Int32, text: String, sentAt: Date = Date()) {
        let msg = RA2HTChatMessage(
            id: "in-\(uid)-\(UUID().uuidString)",
            peerUid: uid,
            isOutgoing: false,
            text: text,
            sentAt: sentAt
        )
        chatThreadsByUid[uid, default: []].append(msg)
        if let idx = friends.firstIndex(where: { $0.uid == uid }) {
            friends[idx].unreadMessageCount += 1
        }
        let threadCopy = chatThreadsByUid[uid] ?? []
        let friendsCopy = friends
        emitOnMain { [weak self] in
            self?.onFriendsChanged?(friendsCopy)
            self?.onChatThreadUpdated?(uid, threadCopy)
        }
    }

    func seedPrivateRoomForSimulation(
        _ summary: RA2HTRoomSummary,
        password: String
    ) {
        let seq = nextSeenSequence
        nextSeenSequence += 1
        simulatedPrivateRoomsByInternalId[summary.internalRoomId] = StoredRoomRecord(
            summary: summary,
            firstSeenSequence: seq,
            password: password
        )
        if summary.displayRoomNumber > 0 {
            fakeToInternalRoomId[summary.displayRoomNumber] = summary.internalRoomId
        }
    }

    func receiveSimulatedRoomInvite(
        _ invite: RA2HTRoomInvite,
        passwordHint: String? = nil
    ) {
        pendingInvites.removeAll { $0.id == invite.id }
        pendingInvites.insert(invite, at: 0)
        if let passwordHint = passwordHint {
            invitePasswordHintsById[invite.id] = passwordHint
        } else {
            invitePasswordHintsById.removeValue(forKey: invite.id)
        }
        emitOnMain { [weak self] in
            self?.onRoomInviteReceived?(invite)
        }
    }

    func chatMessages(forFriendUid uid: Int32) -> [RA2HTChatMessage] {
        chatThreadsByUid[uid] ?? []
    }

    func markChatThreadRead(friendUid: Int32) {
        guard let idx = friends.firstIndex(where: { $0.uid == friendUid }),
              friends[idx].unreadMessageCount > 0
        else {
            return
        }
        friends[idx].unreadMessageCount = 0
        let friendsCopy = friends
        emitOnMain { [weak self] in
            self?.onFriendsChanged?(friendsCopy)
        }
    }

    func sendPrivateMessage(
        toFriendUid uid: Int32,
        text: String,
        completion: @escaping (Result<RA2HTChatMessage, RA2LobbyError>) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Message cannot be empty.")))
            }
            return
        }
        guard case .authenticated = connectionPhase else {
            emitOnMain { completion(.failure(.unauthorized)) }
            return
        }
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }

        let msg = RA2HTChatMessage(
            id: "out-\(uid)-\(UUID().uuidString)",
            peerUid: uid,
            isOutgoing: true,
            text: trimmed,
            sentAt: Date()
        )
        chatThreadsByUid[uid, default: []].append(msg)
        let threadCopy = chatThreadsByUid[uid] ?? []
        emitOnMain { [weak self] in
            self?.onChatThreadUpdated?(uid, threadCopy)
            completion(.success(msg))
        }
    }

    func sendFriendRequest(
        nickname: String,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        let clean = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Enter a player nickname to send a friend request.")))
            }
            return
        }
        if case .authenticated(let me) = connectionPhase,
           me.nickname.caseInsensitiveCompare(clean) == .orderedSame
        {
            emitOnMain {
                completion(.failure(.invalidConfiguration("You cannot send a friend request to yourself.")))
            }
            return
        }
        if friends.contains(where: { $0.nickname.caseInsensitiveCompare(clean) == .orderedSame }) {
            emitOnMain {
                completion(.failure(.invalidConfiguration("\(clean) is already in your friend list.")))
            }
            return
        }
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }
        emitOnMain { completion(.success(())) }
    }

    func respondToFriendRequest(
        requesterUid: Int32,
        accept: Bool,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        _ = requesterUid
        _ = accept
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }
        emitOnMain { completion(.success(())) }
    }

    func deleteFriend(uid: Int32, completion: @escaping (Result<Void, RA2LobbyError>) -> Void) {
        friends.removeAll { $0.uid == uid }
        chatThreadsByUid.removeValue(forKey: uid)
        let friendsCopy = friends
        emitOnMain { [weak self] in
            self?.onFriendsChanged?(friendsCopy)
            completion(.success(()))
        }
    }

    func sendRoomInvite(
        toFriendUid uid: Int32,
        completion: @escaping (Result<Void, RA2LobbyError>) -> Void
    ) {
        guard let room = currentRoomSnapshot, room.status == .waiting else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("You must be inside a waiting room to send a room invitation.")))
            }
            return
        }
        guard let friend = friends.first(where: { $0.uid == uid }) else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("Selected friend could not be found.")))
            }
            return
        }
        guard friend.presence == .inLobby else {
            emitOnMain {
                completion(.failure(.invalidConfiguration("\(friend.nickname) is not currently available in the lobby.")))
            }
            return
        }
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }
        emitOnMain { completion(.success(())) }
    }

    func acceptRoomInvite(
        _ invite: RA2HTRoomInvite,
        password: String?,
        completion: @escaping (Result<RA2RoomStateSnapshot, RA2LobbyError>) -> Void
    ) {
        guard case .authenticated(let profile) = connectionPhase,
              !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            emitOnMain {
                completion(.failure(.unauthorized))
            }
            return
        }
        guard enableOfflineSimulation else {
            emitOnMain {
                completion(.failure(.adapterUnavailable("HTPlatform TCP wire transport is not connected.")))
            }
            return
        }

        let targetNumber = invite.displayRoomNumber > 0 ? invite.displayRoomNumber : invite.internalRoomId
        let resolvedInternalId = invite.internalRoomId > 0
            ? invite.internalRoomId
            : (fakeToInternalRoomId[targetNumber] ?? targetNumber)
        let effectivePassword = password ?? invitePasswordHintsById[invite.id]

        let matchedRecord = liveStoreByKey.values.first(where: {
            $0.summary.internalRoomId == resolvedInternalId || $0.summary.displayRoomNumber == targetNumber
        }) ?? simulatedPrivateRoomsByInternalId[resolvedInternalId]

        if let record = matchedRecord {
            if record.summary.variant == .unsupportedMod {
                pendingInvites.removeAll { $0.id == invite.id }
                invitePasswordHintsById.removeValue(forKey: invite.id)
                emitOnMain {
                    completion(.failure(.invalidConfiguration(
                        RA2HTPlatformPresentation.unsupportedModAlertMessage(for: record.summary)
                    )))
                }
                return
            }
            if record.summary.isStarted {
                pendingInvites.removeAll { $0.id == invite.id }
                invitePasswordHintsById.removeValue(forKey: invite.id)
                emitOnMain {
                    completion(.failure(.notReady("Room #\(record.summary.displayRoomNumber) has already started a match.")))
                }
                return
            }
            if record.summary.currentPlayers >= record.summary.maxPlayers {
                pendingInvites.removeAll { $0.id == invite.id }
                invitePasswordHintsById.removeValue(forKey: invite.id)
                emitOnMain {
                    completion(.failure(.roomFull))
                }
                return
            }
            if !record.password.isEmpty || record.summary.isPasswordProtected {
                let supplied = effectivePassword ?? ""
                if !record.password.isEmpty && supplied != record.password {
                    pendingInvites.removeAll { $0.id == invite.id }
                    invitePasswordHintsById.removeValue(forKey: invite.id)
                    emitOnMain {
                        completion(.failure(.unauthorized))
                    }
                    return
                }
            }
        }

        pendingInvites.removeAll { $0.id == invite.id }
        invitePasswordHintsById.removeValue(forKey: invite.id)

        if let privateRecord = simulatedPrivateRoomsByInternalId[resolvedInternalId],
           !liveStoreByKey.values.contains(where: { $0.summary.internalRoomId == resolvedInternalId })
        {
            let roomSummary = privateRecord.summary
            let displayNo = roomSummary.displayRoomNumber > 0 ? roomSummary.displayRoomNumber : targetNumber
            var slots = (1...8).map { RA2RoomSlot.emptySlot(number: $0) }
            slots[0] = RA2RoomSlot(
                slot: 1,
                kind: .human,
                clientId: "ht-host-\(resolvedInternalId)",
                playerId: "\(invite.senderUid > 0 ? invite.senderUid : 10001)",
                name: invite.senderNickname.isEmpty ? "RoomHost" : invite.senderNickname,
                platform: "win",
                isHost: true,
                ready: true,
                autoReady: false,
                online: true,
                difficulty: nil,
                side: 1,
                color: 1,
                pos: "0",
                team: 0,
                lanIP: nil,
                tunnelIPFormat: "uint32"
            )
            slots[1] = RA2RoomSlot(
                slot: 2,
                kind: .human,
                clientId: clientId,
                playerId: "\(profile.uid)",
                name: profile.nickname,
                platform: "ipad",
                isHost: false,
                ready: false,
                autoReady: false,
                online: true,
                difficulty: nil,
                side: 8,
                color: 2,
                pos: "",
                team: 0,
                lanIP: nil,
                tunnelIPFormat: "dotted"
            )
            var settings = RA2RoomMatchSettings(mapName: roomSummary.mapName)
            if roomSummary.variant == .classicRA2 {
                settings.rules.ra2Mode = true
            }
            let snap = RA2RoomStateSnapshot(
                rev: 1,
                roomId: "\(displayNo)",
                roomName: roomSummary.roomName,
                hostName: invite.senderNickname.isEmpty ? "RoomHost" : invite.senderNickname,
                hostClientId: "ht-host-\(resolvedInternalId)",
                status: .waiting,
                networkMode: .tunnel,
                detectedLanIP: "",
                availableLanIPs: [],
                tunnelIP: "",
                httpPort: 17411,
                udpPort: 50000,
                useHTTPS: false,
                requiresToken: !privateRecord.password.isEmpty || roomSummary.isPasswordProtected,
                maps: [RA2LobbyMapItem(id: roomSummary.mapName, label: roomSummary.mapName, minPlayers: 2, maxPlayers: roomSummary.maxPlayers)],
                settings: settings,
                slots: slots,
                pendingLaunchForClient: false,
                serverHostAddress: activeServerHost
            )
            isHosting = false
            currentRoomSnapshot = snap
            emitOnMain { [weak self] in
                self?.onRoomStateChanged?(snap)
                completion(.success(snap))
            }
            return
        }

        joinRoomByNumber(targetNumber, password: effectivePassword, completion: completion)
    }

    func dismissRoomInvite(id: String) {
        pendingInvites.removeAll { $0.id == id }
        invitePasswordHintsById.removeValue(forKey: id)
    }

    // MARK: - Internal Snapshot Builder

    private var activeServerHost: String {
        serverNodes.first(where: { $0.id == activeServerId })?.host ?? "svr.htplat.com"
    }

    private func setConnectionPhase(_ next: RA2HTConnectionPhase) {
        connectionPhase = next
        emitOnMain { [weak self] in
            self?.onConnectionPhaseChanged?(next)
        }
    }

    private func rebuildAndEmitDirectorySnapshot() {
        let sourceStore = (isDirectoryFrozen ? frozenBaseStoreByKey : nil) ?? liveStoreByKey
        let partitions = Array(Set(liveStoreByKey.values.map { $0.summary.shardId })).sorted()
        let totalCount = liveStoreByKey.count

        let trimmedSearch = roomQuery.searchText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        var matched: [StoredRoomRecord] = []
        matched.reserveCapacity(sourceStore.count)

        for record in sourceStore.values {
            let room = record.summary
            if roomQuery.onlyWaiting && room.isStarted {
                continue
            }
            if roomQuery.hideUnsupportedMods && room.variant == .unsupportedMod {
                continue
            }
            if roomQuery.variant != .all && room.variant != roomQuery.variant {
                continue
            }
            if roomQuery.category != .all && room.category != roomQuery.category {
                continue
            }
            if let wantedPartition = roomQuery.partitionId, room.shardId != wantedPartition {
                continue
            }
            if !trimmedSearch.isEmpty {
                let numStr = String(room.displayRoomNumber)
                let internalStr = String(room.internalRoomId)
                let hitsNumber = numStr.contains(trimmedSearch) || ("#" + numStr).contains(trimmedSearch) || internalStr == trimmedSearch
                let hitsTitle = room.roomName.lowercased().contains(trimmedSearch)
                let hitsMap = room.mapName.lowercased().contains(trimmedSearch)
                if !hitsNumber && !hitsTitle && !hitsMap {
                    continue
                }
            }
            matched.append(record)
        }

        // Anti-jumping deterministic order: Waiting rooms before In-Game rooms, then stable
        // arrival sequence (never sorting by volatile currentPlayers count!).
        matched.sort { lhs, rhs in
            if lhs.summary.isStarted != rhs.summary.isStarted {
                return !lhs.summary.isStarted && rhs.summary.isStarted
            }
            if lhs.firstSeenSequence != rhs.firstSeenSequence {
                return lhs.firstSeenSequence < rhs.firstSeenSequence
            }
            return lhs.summary.displayRoomNumber < rhs.summary.displayRoomNumber
        }

        snapshotRevision += 1
        let snap = RA2HTRoomDirectorySnapshot(
            revision: snapshotRevision,
            rooms: matched.map { $0.summary },
            totalOnlineRoomsCount: totalCount,
            availablePartitions: partitions,
            isFrozen: isDirectoryFrozen,
            pendingBufferedUpdatesCount: isDirectoryFrozen ? bufferedUpdatesWhileFrozen : 0,
            updatedAt: Date()
        )
        roomDirectorySnapshot = snap
        emitOnMain { [weak self] in
            self?.onRoomDirectoryChanged?(snap)
        }
    }

    private func emitOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
