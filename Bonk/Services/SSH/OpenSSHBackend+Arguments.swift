#if os(macOS)
    import Foundation
    import os.log

    // MARK: - SSH argument construction (extracted)

    extension OpenSSHBackend {
        /// Quote an `-o` value for ssh_config parsing. List-type options
        /// (notably UserKnownHostsFile) split on unquoted whitespace, so an
        /// unquoted "…/Application Support/…" path silently becomes two paths.
        /// No-op when quoting is unneeded.
        private func sshConfigQuote(_ value: String) -> String {
            guard value.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "\\" }) else { return value }
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        func sshArguments(
            pty: Bool,
            command: String?,
            additionalOptions: [String],
            attemptID: String,
            knownHostsPath: String,
            jumpKnownHostsPath: String? = nil
        ) -> [String] {
            var args: [String] = []
            args += pty ? ["-tt"] : ["-o", "RequestTTY=no"]
            args += commonOpenSSHArguments(
                additionalOptions: additionalOptions,
                attemptID: attemptID,
                knownHostsPath: knownHostsPath,
                jumpKnownHostsPath: jumpKnownHostsPath
            )
            args += ["-p", String(config.port), "\(config.username)@\(config.host)"]
            if let command {
                args.append(command)
            }
            return args
        }

        func sftpArguments(
            attemptID: String,
            knownHostsPath: String,
            jumpKnownHostsPath: String? = nil
        ) -> [String] {
            // -B must stay under sftp-server's 256 KiB message cap (with
            // protocol overhead); 262144 gets the transfer killed with
            // "Outbound message too long". 64K matches the Citadel chunk size.
            var args = commonOpenSSHArguments(
                // -C: let ssh deflate; `SFTPCompressionStrategy.shouldCompress`
                // design intent. Note fast LANs can slightly lose, but slow
                // links win; this is applied unconditionally here.
                additionalOptions: ["-B", "65536", "-R", "64", "-C"],
                attemptID: attemptID,
                knownHostsPath: knownHostsPath,
                jumpKnownHostsPath: jumpKnownHostsPath
            )
            args += ["-P", String(config.port), "\(config.username)@\(config.host)"]
            return args
        }

        func commonOpenSSHArguments(
            additionalOptions: [String],
            attemptID: String,
            knownHostsPath: String,
            jumpKnownHostsPath: String? = nil
        ) -> [String] {
            var args: [String] = []
            if config.bypassControlMaster {
                args += ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
            } else {
                args += ["-o", "ControlMaster=auto", "-o", "ControlPersist=300", "-o", "ControlPath=\(controlPath)"]
            }
            args += [
                "-o", "StrictHostKeyChecking=yes",
                "-o", "UserKnownHostsFile=\(sshConfigQuote(knownHostsPath))",
                "-o", "GlobalKnownHostsFile=/dev/null",
                "-o", "NumberOfPasswordPrompts=1",
                "-o", "ConnectTimeout=10",
                // No Kerberos/GSSAPI: the app supplies its own credentials via
                // askpass/responder. GSSAPI otherwise adds KDC/reverse-DNS stalls
                // to every cold connect before falling back.
                "-o", "GSSAPIAuthentication=no",
                // Keepalive 15s × 3 misses — beat server-side idle drop so the
                // reconnect spinner appears before the user's next keystroke
                "-o", "ServerAliveInterval=15",
                "-o", "ServerAliveCountMax=3",
                "-o", "TCPKeepAlive=yes",
                // P2  QoS ：GCM ， QoS
                "-o", "Ciphers=\(SFTPCompressionStrategy.preferredCiphers)",
                "-o", "MACs=\(SFTPCompressionStrategy.preferredMACs)",
                "-o", "IPQoS=throughput",
            ]
            args += legacyRSACompatibilityArguments()
            if let req = config.algorithmRequirements, !req.isEmpty {
                args += algorithmRequirementsArguments(req)
            }
            args += authenticationArguments(for: config.authMethod)
            if let proxyCommand = jumpProxyCommand(
                attemptID: attemptID, jumpKnownHostsPath: jumpKnownHostsPath ?? knownHostsPath
            ) {
                args += ["-o", "ProxyCommand=\(proxyCommand)"]
            }
            args += identityArguments()
            args += additionalOptions
            return args
        }

        func identityArguments() -> [String] {
            var args: [String] = []
            if let targetIdentityFile {
                args += ["-i", targetIdentityFile.path]
            }
            if let targetCertificateFile {
                args += ["-o", "CertificateFile=\(targetCertificateFile.path)"]
            }
            return args
        }

        func legacyRSACompatibilityArguments() -> [String] {
            ["-o", "HostKeyAlgorithms=+rsa-sha2-512,rsa-sha2-256", "-o", "PubkeyAcceptedAlgorithms=+rsa-sha2-512,rsa-sha2-256"]
        }

        func algorithmRequirementsArguments(_ req: SSHAlgorithmRequirements) -> [String] {
            var args: [String] = []
            if !req.kex.isEmpty {
                args += ["-o", "KexAlgorithms=+\(req.kex.joined(separator: ","))"]
            }
            if !req.hostKey.isEmpty {
                args += ["-o", "HostKeyAlgorithms=+\(req.hostKey.joined(separator: ","))"]
            }
            if !req.cipher.isEmpty {
                args += ["-o", "Ciphers=+\(req.cipher.joined(separator: ","))"]
            }
            if !req.mac.isEmpty {
                args += ["-o", "MACs=+\(req.mac.joined(separator: ","))"]
            }
            return args
        }

        func authenticationArguments(for authMethod: SSHAuthMethod?) -> [String] {
            switch authMethod {
            case .password:
                ["-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes", "-o", "PubkeyAuthentication=no"]
            case .privateKey, .certificate:
                ["-o", "PreferredAuthentications=publickey,keyboard-interactive", "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=yes"]
            case .secureEnclaveKey:
                ["-o", "PreferredAuthentications=publickey,keyboard-interactive", "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=yes"]
            case nil:
                ["-o", "PreferredAuthentications=password,keyboard-interactive,publickey", "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes"]
            }
        }

        func jumpProxyCommand(attemptID: String, jumpKnownHostsPath: String) -> String? {
            guard let jumpHost = config.jumpHost else { return nil }
            var args = [
                "/usr/bin/ssh", "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=\(sshConfigQuote(jumpKnownHostsPath))",
                "-o", "GlobalKnownHostsFile=/dev/null", "-o", "NumberOfPasswordPrompts=1",
                "-o", "ConnectTimeout=10", "-p", String(jumpHost.port),
            ]
            args += legacyRSACompatibilityArguments()
            args += authenticationArguments(for: jumpHost.authMethod)
            if let jumpIdentityFile {
                args += ["-i", jumpIdentityFile.path]
            }
            if let jumpCertificateFile {
                args += ["-o", "CertificateFile=\(jumpCertificateFile.path)"]
            }
            args += ["-W", "%h:%p", "\(jumpHost.username)@\(jumpHost.host)"]
            var command = args.map(Self.shellQuote).joined(separator: " ")
            if let jumpPassword = password(from: jumpHost.authMethod) {
                let askpassPath = writeAskPassScript(jumpPassword, attemptID: attemptID, host: jumpHost.host, username: jumpHost.username)
                jumpAskpassPath = askpassPath
                command = "env SSH_ASKPASS=\(Self.shellQuote(askpassPath)) SSH_ASKPASS_REQUIRE=force DISPLAY=:0 " + command
                Log.ssh.info("[ASKPASS] attempt=\(attemptID) script=\(askpassPath) host=\(jumpHost.host) username=\(jumpHost.username) passwordLength=\(jumpPassword.count) fp=\(Self.passwordFingerprint(jumpPassword)) DISPLAY=:0")
                // askpass  stdout cat secret
                if let data = try? Data(contentsOf: URL(fileURLWithPath: askpassPath)), let txt = String(data: data, encoding: .utf8), !(txt.contains("cat \"") || txt.contains("printf '%s\\n'")) {
                    Log.ssh.error("[ASKPASS] jump script polluted \(txt.prefix(120), privacy: .public)")
                }
            }
            Log.ssh.info("[JUMP] ProxyCommand: \(command)")
            return command
        }
    }
#endif
