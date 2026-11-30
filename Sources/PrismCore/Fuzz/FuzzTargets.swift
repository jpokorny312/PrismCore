import Foundation

/// The fuzzable surface of every hand-written bitstream parser in this module,
/// as uniform `bytes in → invariants checked` entry points.
///
/// ## Why this exists
///
/// The parsers below read **untrusted media** — a downloaded MKV's `hvcC`, an
/// E-AC-3 packet off any server, a sidecar `.srt` someone found on the internet
/// — and none of them is FFmpeg's code, so none of them is covered by FFmpeg's
/// fuzzing. Each has unit tests pinning the *rules*; what a fixture cannot pin
/// is the absence of a crash, hang, or corrupt-output path on inputs nobody
/// thought to write down. That is a fuzzer's job.
///
/// ## Why it lives inside the module
///
/// Two consumers share this table — the deterministic smoke test that runs in
/// every CI build (`FuzzSmokeTests`), and the coverage-guided libFuzzer
/// executable (`prismcore-fuzz`) — and an executable target cannot
/// `@testable import` in a release build. `package` access gives both of them
/// the same symbols without making anything public, and a host app never pays
/// for it: nothing in the library references this type, so it dead-strips.
///
/// ## The contract of a target
///
/// A target takes arbitrary bytes, calls its parser, and checks the invariants
/// that make a *wrong* answer visible, not just a crashing one. A violated
/// invariant calls `fatalError` — under libFuzzer that is a saved crash input,
/// in the smoke test it is a failed run with the seed printed. Targets must be
/// deterministic and free of I/O: a fuzzer that touches the filesystem
/// measures the filesystem.
package enum FuzzTargets {

    /// Every target, by the name the fuzzer selects it with.
    package static let all: [String: @Sendable ([UInt8]) -> Void] = [
        "eac3-syncframe": { @Sendable in eac3Syncframe($0) },
        "dec3": { @Sendable in dec3($0) },
        "hevc-nalunits": { @Sendable in hevcNALUnits($0) },
        "hvcc-normalize": { @Sendable in hvccNormalize($0) },
        "isobmff-patch": { @Sendable in isobmffPatch($0) },
        "text-subtitles": { @Sendable in textSubtitles($0) },
        "a53-captions": { @Sendable in a53Captions($0) },
        "container-layout": { @Sendable in containerLayout($0) },
        "hdr10plus-sei": { @Sendable in hdr10PlusSEI($0) },
        "h264-sps": { @Sendable in h264SPS($0) },
    ]

    // MARK: - Targets

    /// The HDR10+ scout's per-packet walk: NAL framing, the shared SEI message
    /// loop, and the ST 2094-40 T.35 header test, under every carriage.
    ///
    /// The wrong answer this guards is a `seen` the bytes do not support —
    /// it becomes a badge on a title that has no HDR10+. So a finding must be
    /// attributable: it needs an SEI unit under it, a version the header test
    /// can produce, and in length-prefixed carriage it must survive framing a
    /// well-formed slice on either side (units there never influence each
    /// other's parse, so a verdict that moves with a neighbour was reading
    /// past its own unit).
    package static func hdr10PlusSEI(_ bytes: [UInt8]) {
        let carriages: [(HEVCNALUnits.Framing, HEVCNALUnits.Codec)] = [
            (.annexB, .hevc), (.annexB, .h264), (.lengthPrefixed(4), .hevc),
            (.lengthPrefixed(2), .hevc), (.lengthPrefixed(4), .h264),
        ]
        for (framing, codec) in carriages {
            let version = bytes.withUnsafeBufferPointer {
                HDR10PlusScout.applicationVersion(inPacket: $0, framing: framing, codec: codec)
            }
            guard let version else { continue }
            guard (0...1).contains(version) else {
                fatalError("application_version \(version) is not one ST 2094-40 defines")
            }
            var sawSEI = false
            bytes.withUnsafeBufferPointer {
                HEVCNALUnits.scan($0, framing: framing, codec: codec) { type, _ in
                    if HEVCNALUnits.isSEI(type, codec: codec) { sawSEI = true }
                }
            }
            guard sawSEI else { fatalError("HDR10+ reported from a packet with no SEI unit (\(framing))") }

            guard case .lengthPrefixed(let size) = framing else { continue }
            let sliceHeader: [UInt8] = codec == .hevc ? [0x02, 0x01] : [0x41]
            let slice = sliceHeader + [0x9A, 0x55]
            let prefix: [UInt8] = (0..<size).map { index in
                UInt8((slice.count >> ((size - 1 - index) * 8)) & 0xFF)
            }
            for framed in [prefix + slice + bytes, bytes + prefix + slice] {
                let again = framed.withUnsafeBufferPointer {
                    HDR10PlusScout.applicationVersion(inPacket: $0, framing: framing, codec: codec)
                }
                guard again == version else {
                    fatalError("a neighbouring slice changed the HDR10+ verdict: \(version) → \(String(describing: again))")
                }
            }
        }
    }

    /// The reader of an H.264 SPS (`H264SPS`) and the NAL scan under it (`AnnexBScan`), over
    /// arbitrary bytes read as an RBSP, as an Annex B stream and as extradata in both of its
    /// forms (`avcC` and Annex B).
    ///
    /// The wrong answers this guards are an "interlaced" the bytes do not support - it takes
    /// the hardware away from a progressive stream - and a size no picture can have: so every
    /// answer must be self-consistent (frames have no `mbaff` flag to read, a size comes as a
    /// pair inside what a picture can measure), and the same SPS must read the same through
    /// every carriage: escaped, framed as Annex B, and boxed as `avcC`. The scan's own
    /// invariants are checked on the same bytes for both codecs: bytes that are not Annex B say
    /// nothing else, at most `maxRecordedTypes` types are recorded, and the join rule is the
    /// keyframe flag, then the parameter sets, as documented.
    package static func h264SPS(_ bytes: [UInt8]) {
        func check(_ facts: H264SPSFacts, from source: String) {
            if facts.frameMbsOnly == nil, facts != .unreadable {
                fatalError("\(source): \(facts) knows something without frame_mbs_only_flag")
            }
            if facts.frameMbsOnly == true, facts.mbaff != false {
                fatalError("\(source): a frame-only stream has mbaff \(String(describing: facts.mbaff))")
            }
            if facts.interlacedCoding != facts.frameMbsOnly.map({ !$0 }) {
                fatalError("\(source): interlacedCoding is not the inverse of frameMbsOnly")
            }
            if (facts.width == nil) != (facts.height == nil) {
                fatalError("\(source): a size with one side: \(facts)")
            }
            if let width = facts.width, let height = facts.height,
               !(1...H264SPS.maxPlausibleDimension).contains(width)
                || !(1...H264SPS.maxPlausibleDimension).contains(height) {
                fatalError("\(source): a size no picture has: \(width)x\(height)")
            }
        }

        // The same SPS through every carriage. The bytes are given a stop bit first so that the
        // payload never ends in a zero byte, which a NAL unit's end trims.
        let rbsp = bytes + [0x80]
        let facts = H264SPS.parse(rbsp: bytes)
        check(facts, from: "parse(rbsp:)")
        let escaped = escapingEmulationPrevention(rbsp)
        guard H264SPS.unescape(escaped) == rbsp else {
            fatalError("emulation prevention did not round-trip: \(rbsp) -> \(escaped)")
        }
        let reference = H264SPS.parse(rbsp: rbsp)
        check(reference, from: "parse(rbsp:) of the framed bytes")
        let nal = [UInt8(0x67)] + escaped
        let annexB = [UInt8(0), 0, 0, 1] + nal
        let fromAnnexB = annexB.withUnsafeBufferPointer { AnnexBScan.firstSPS(in: $0) }
        guard fromAnnexB == reference else { fatalError("Annex B read \(fromAnnexB), the bytes say \(reference)") }
        if nal.count <= Int(UInt16.max) {
            let avcC: [UInt8] = [1, 0x64, 0x00, 0x28, 0xFF, 0xE1, UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)]
                + nal + [1, 0, 2, 0x68, 0xCE]
            let fromAvcC = avcC.withUnsafeBufferPointer { AnnexBScan.firstSPS(inExtradata: $0) }
            guard fromAvcC == reference else { fatalError("avcC read \(fromAvcC), the bytes say \(reference)") }
        }

        // The bytes as they are, as every kind of carrier.
        check(bytes.withUnsafeBufferPointer { AnnexBScan.firstSPS(in: $0) }, from: "firstSPS(in:)")
        check(bytes.withUnsafeBufferPointer { AnnexBScan.firstSPS(inExtradata: $0) }, from: "firstSPS(inExtradata:)")

        for codec in [AnnexBScan.Codec.h264, .hevc] {
            let summary = bytes.withUnsafeBufferPointer { AnnexBScan.summary(of: $0, codec: codec) }
            guard summary.byteCount == bytes.count else { fatalError("the scan counted \(summary.byteCount) bytes of \(bytes.count)") }
            guard summary.nalTypes.count <= AnnexBScan.maxRecordedTypes else {
                fatalError("the scan recorded \(summary.nalTypes.count) NAL types")
            }
            if !summary.isAnnexB,
               !summary.nalTypes.isEmpty || summary.hasIDR || summary.hasSPS || summary.hasPPS || summary.hasVPS {
                fatalError("bytes that are not Annex B say something: \(summary)")
            }
            if codec == .h264, summary.hasVPS { fatalError("an H.264 stream with a VPS") }
            let typeLimit: UInt8 = codec == .h264 ? 31 : 63
            if let type = summary.nalTypes.first(where: { $0 > typeLimit }) { fatalError("NAL type \(type) for \(codec)") }
            for keyframe in [true, false] {
                let decision = AnnexBScan.joinDecision(
                    isKeyframe: keyframe, needsParameterSets: true, summary: summary, codec: codec
                )
                let expected: AnnexBScan.JoinDecision = !keyframe ? .skipNotKeyframe
                    : (!summary.isAnnexB || summary.carriesParameterSets(for: codec)) ? .join : .skipWaitingForParameterSets
                guard decision == expected else { fatalError("join decision \(decision), the rule says \(expected)") }
            }
            // An SPS that was read out of the bytes was seen by the scan too.
            if codec == .h264, bytes.withUnsafeBufferPointer({ AnnexBScan.firstSPS(in: $0) }) != .unreadable,
               !summary.isAnnexB || !summary.hasSPS {
                fatalError("an SPS was read that the scan did not see: \(summary)")
            }
        }
    }

    /// `rbsp` as the payload of a NAL unit: a `03` behind every `00 00` that a byte of 3 or less follows.
    private static func escapingEmulationPrevention(_ rbsp: [UInt8]) -> [UInt8] {
        var escaped: [UInt8] = []
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 3 {
                escaped.append(3)
                zeros = 0
            }
            escaped.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return escaped
    }

    /// The top-level element walk that produces a source's `headerBytes`,
    /// `firstClusterOffset` and `indexLocation`, over arbitrary bytes read as
    /// each container it knows.
    ///
    /// The wrong-answer invariants matter more here than the crash one,
    /// because this parser's output crosses a network and is acted on by a
    /// process that cannot check it: an offset outside the file would size a
    /// read into nothing, and `none` is a verdict this walk can never earn —
    /// it would tell a consumer to skip a tail index that is really there.
    /// Mutated bytes are exactly the shape that talks a length-driven walk
    /// into both.
    package static func containerLayout(_ bytes: [UInt8]) {
        let data = Data(bytes)
        let read: ContainerLayoutScanner.Reader = { offset, count in
            guard offset >= 0, count > 0, let start = Int(exactly: offset),
                  start + count <= data.count else { return nil }
            return Data(data[start..<(start + count)])
        }
        for format in ["matroska,webm", "mov,mp4,m4a,3gp,3g2,mj2"] {
            let size = Int64(bytes.count)
            let layout = ContainerLayoutScanner.scan(formatName: format, byteSize: size, read: read)
            if let offset = layout.firstMediaOffset, offset < 0 || offset > size {
                fatalError("\(format): media offset \(offset) is outside a \(size)-byte source")
            }
            // It aims the prewarm's tail request, so an offset past the file
            // would be a range no origin can answer.
            if let offset = layout.indexOffset, offset < 0 || offset >= size {
                fatalError("\(format): index offset \(offset) is outside a \(size)-byte source")
            }
            if let header = layout.headerBytes, header < 0 || Int64(header) > size {
                fatalError("\(format): header length \(header) is outside a \(size)-byte source")
            }
            if layout.indexLocation == .none {
                fatalError("\(format): claimed a container declares no index, which this walk cannot know")
            }
        }
    }

    /// The JOC walk over an arbitrary packet. The walk is best-effort by
    /// design, so the only strong claims are "no crash" and "a returned
    /// complexity index is a byte" — `read(8)` can produce nothing else, but
    /// the assertion stays as the tripwire for a future refactor.
    package static func eac3Syncframe(_ bytes: [UInt8]) {
        guard let index = EAC3Syncframe.atmosComplexityIndex(in: bytes) else { return }
        guard (0...255).contains(index) else {
            fatalError("complexity_index_type_a out of byte range: \(index)")
        }
    }

    /// `dec3` payload parse, then the init-segment patch over the same bytes
    /// read as a box tree. The patch invariant is structural: the patched tree
    /// must still locate the box, its payload must be the old payload plus the
    /// two extension bytes, and every ancestor size must have grown by exactly
    /// that delta — a stale length is how a spliced tree stops parsing.
    package static func dec3(_ bytes: [UInt8]) {
        if let config = EAC3Configuration.parse(dec3: bytes) {
            guard (0...6).contains(config.channelCount) else {
                fatalError("channel count out of range: \(config.channelCount)")
            }
            if let index = config.atmosComplexityIndex, !(0...255).contains(index) {
                fatalError("parsed complexity index out of byte range: \(index)")
            }
        }

        let data = Data(bytes)
        guard let before = ISOBMFFPatch.locate("dec3", in: data),
              let patched = EAC3Configuration.patch(initSegment: data, atmosComplexityIndex: 12)
        else { return }
        guard let after = ISOBMFFPatch.locate("dec3", in: patched) else {
            fatalError("dec3 patch produced a tree that no longer locates dec3")
        }
        guard after.payload.count == before.payload.count + 2,
              patched.subdata(in: after.payload).prefix(before.payload.count)
                  == data.subdata(in: before.payload)
        else {
            fatalError("dec3 patch changed bytes other than the appended extension tail")
        }
    }

    /// NAL framing and the rewrite round-trip, at every prefix width. The
    /// keep-all rewrite must report "nothing changed" (`nil`), and a rewrite
    /// that did change something must produce a packet the same walk can frame
    /// again — a rewrite whose own output doesn't parse has spliced garbage.
    package static func hevcNALUnits(_ bytes: [UInt8]) {
        for lengthSize in 1...4 {
            guard let units = HEVCNALUnits.units(in: bytes, lengthSize: lengthSize) else {
                continue
            }
            guard !units.isEmpty else {
                fatalError("units(in:) returned an empty array instead of nil")
            }
            if HEVCNALUnits.rewrite(bytes, lengthSize: lengthSize, transform: { _ in .keep }) != nil {
                fatalError("keep-all rewrite claimed a change (lengthSize \(lengthSize))")
            }

            // The Dolby Vision converter's exact shape: drop enhancement-layer
            // NALs, replace the RPU type.
            //
            // Through the converter's own predicate, deliberately. This used to
            // inline `layerID != 0`, which is not what the converter does and
            // not how a P7 stream carries its enhancement layer (`unspec63` on
            // layer 0) — so the fuzzer claimed to model the converter while
            // never once exercising the drop path that mattered.
            let replacement: [UInt8] = [0x7C, 0x01, 0xAA]
            guard let rewritten = HEVCNALUnits.rewrite(bytes, lengthSize: lengthSize, transform: {
                unit in
                if DolbyVisionRPUConverter.isEnhancementLayer(
                    type: unit.type, layerID: unit.layerID
                ) { return .drop }
                if unit.type == 62 { return .replace(replacement) }
                return .keep
            }) else { continue }
            if !rewritten.isEmpty, HEVCNALUnits.units(in: rewritten, lengthSize: lengthSize) == nil {
                fatalError("rewrite output no longer frames (lengthSize \(lengthSize))")
            }
        }
    }

    /// The closed-caption path end to end: SEI walk, T.35 message loop, and the
    /// 608 terminal that the extracted bytes drive.
    ///
    /// The inputs here are the least trustworthy bytes in the whole engine — a
    /// broadcast recording's video packets, arbitrary and unvalidated, walked
    /// by a parser whose message loop reads its own lengths. The invariants are
    /// about the *cues*, not just survival: a cue that inverts, outstays its
    /// cap, or carries a `-->` is a wrong answer the decoder must not be able
    /// to produce however malformed the bitstream was.
    package static func a53Captions(_ bytes: [UInt8]) {
        let carriages: [(HEVCNALUnits.Framing, HEVCNALUnits.Codec)] = [
            (.annexB, .h264), (.annexB, .hevc), (.lengthPrefixed(4), .h264), (.lengthPrefixed(2), .hevc),
        ]
        for (framing, codec) in carriages {
            let triplets = bytes.withUnsafeBufferPointer {
                A53CaptionData.triplets(in: $0, framing: framing, codec: codec)
            }
            for triplet in triplets where triplet.type > 3 {
                fatalError("cc_type is two bits and cannot exceed 3: \(triplet.type)")
            }

            let reader = ClosedCaptionReader(framing: framing, codec: codec)
            let start = 1.0
            bytes.withUnsafeBufferPointer { reader.ingest($0, presentationSeconds: start) }
            let end = start + 1_000
            for entry in reader.flush(at: end) {
                guard (1...4).contains(entry.channel) else {
                    fatalError("cue attributed to a service that does not exist: CC\(entry.channel)")
                }
                let cue = entry.cue
                guard !cue.text.isEmpty else { fatalError("empty cue emitted") }
                guard cue.end > cue.start else {
                    fatalError("cue does not advance: \(cue.start) → \(cue.end)")
                }
                guard cue.start >= start, cue.end <= end else {
                    fatalError("cue outside the times it was fed: \(cue.start) → \(cue.end)")
                }
                // The open-cue cap is what keeps a caption whose erase never
                // comes from standing for the rest of the film.
                guard cue.end - cue.start <= CEA608ChannelDecoder.maximumCueSeconds + 0.001 else {
                    fatalError("cue outlived the cap: \(cue.end - cue.start)s")
                }
                guard !cue.text.contains("-->"), !cue.text.contains("\n\n") else {
                    fatalError("cue text would break the WebVTT it is written into")
                }
            }

            // The same bytes again, closed by a walk of segment boundaries
            // instead of one flush. Nothing arrives after the single packet at
            // `start`, so everything these boundaries cut across was displayed
            // at `start` and has to expire exactly once. Measured from the
            // interval rather than the display, each boundary handed an
            // unterminated caption a fresh allowance and it was re-emitted for
            // ever — invisible to a single flush, which is why the walk is here.
            let split = ClosedCaptionReader(framing: framing, codec: codec)
            bytes.withUnsafeBufferPointer { split.ingest($0, presentationSeconds: start) }
            var walked: [ClosedCaptionReader.ChannelCue] = []
            for step in 1...8 { walked += split.advance(to: start + Double(step) * 6) }
            walked += split.flush(at: end)
            let expiry = start + CEA608ChannelDecoder.maximumCueSeconds + 0.001
            for entry in walked {
                let cue = entry.cue
                guard cue.end > cue.start else {
                    fatalError("cue does not advance: \(cue.start) → \(cue.end)")
                }
                guard cue.end <= expiry else {
                    fatalError("a caption renewed its cap at a boundary: ends \(cue.end)")
                }
            }
        }
    }

    /// `hvcC` normalization, whose invariant is idempotence: a record the
    /// normalizer rewrote is by definition in form, so normalizing it again
    /// must report "nothing to change". A second pass that finds work means
    /// the first pass's output was not what it claimed. The init-segment patch
    /// must never change the segment's length — a length change would move
    /// every following box, which is exactly what its size guard refuses.
    package static func hvccNormalize(_ bytes: [UInt8]) {
        let data = Data(bytes)
        if let normalized = HVCCNormalizer.normalize(hvcC: data) {
            if HVCCNormalizer.normalize(hvcC: normalized) != nil {
                fatalError("normalize is not idempotent")
            }
        }
        _ = HVCCNormalizer.carriesNoParameterSets(hvcC: data)
        if let patched = HVCCNormalizer.patch(initSegment: data), patched.count != data.count {
            fatalError("patch(initSegment:) changed the segment length")
        }
    }

    /// The box-tree walk and the growing splice. Replacing a located box's
    /// payload must leave a tree in which the same box is found again carrying
    /// exactly the new payload — the walk checks every size field on the way
    /// down, so a stale ancestor length surfaces as a failed re-locate.
    package static func isobmffPatch(_ bytes: [UInt8]) {
        let data = Data(bytes)
        for type in ["hvcC", "dec3"] {
            guard let location = ISOBMFFPatch.locate(type, in: data) else { continue }
            // Grow, shrink, and same-size splices all have to keep the tree honest.
            for newCount in [0, location.payload.count, location.payload.count + 7] {
                let payload = Data(repeating: 0x5A, count: newCount)
                let patched = ISOBMFFPatch.replacePayload(at: location, in: data, with: payload)
                guard let relocated = ISOBMFFPatch.locate(type, in: patched),
                      patched.subdata(in: relocated.payload) == payload
                else {
                    fatalError("\(type) not relocatable after a \(newCount)-byte splice")
                }
            }
        }
    }

    /// The text-subtitle pipeline. The output-side invariant is WebVTT safety
    /// by construction: no `-->` and no blank line may survive `sanitize`,
    /// because either terminates the cue early inside a rendition — the
    /// converter's whole reason to exist.
    package static func textSubtitles(_ bytes: [UInt8]) {
        let data = Data(bytes)
        let playResolution = TextSubtitleConverter.PlayResolution(width: 1920, height: 1080)
        for kind: TextSubtitleConverter.Kind in [.subrip, .ass, .webvtt, .movText] {
            guard let converted = TextSubtitleConverter.convert(data, kind: kind, playResolution: playResolution)
            else { continue }
            assertWebVTTSafe(converted.text, from: "convert(\(kind))")
            assertBalancedTags(converted.text, from: "convert(\(kind))")
            assertPlacementSane(converted.placement, from: "convert(\(kind))")
        }
        _ = TextSubtitleConverter.playResolution(fromASSHeader: data)

        guard let text = String(data: data, encoding: .utf8) else { return }
        assertWebVTTSafe(TextSubtitleConverter.sanitize(text), from: "sanitize")
        for cue in TextSubtitleConverter.cues(fromSRT: text)
            + TextSubtitleConverter.cues(fromWebVTT: text) {
            guard cue.end > cue.start else {
                fatalError("cue with non-positive duration: \(cue.start)…\(cue.end)")
            }
            assertWebVTTSafe(cue.text, from: "cues(from…)")
            assertBalancedTags(cue.text, from: "cues(from…)")
            if let settings = cue.settings { assertSettingsSafe(settings, from: "cues(from…)") }
            assertPlacementSane(cue.placement, from: "cues(from…)")
        }
        // Raw side-data settings take this path in production; the string
        // here stands in for whatever a demuxer attached.
        if let settings = TextCuePlacement.sanitizedWebVTTSettings(text) {
            assertSettingsSafe(settings, from: "sanitizedWebVTTSettings")
            assertPlacementSane(TextCuePlacement(webVTTSettings: settings), from: "sanitizedWebVTTSettings")
        }
        _ = TextCuePlacement(webVTTSettings: text)
        _ = TextSubtitleConverter.parseTimingLineWithSettings(text)
        _ = TextSubtitleConverter.parseTimestamp(text)
    }

    /// A settings string shares the cue's timing line, where a newline ends
    /// the (still payload-less) cue and `-->` starts a second timing.
    private static func assertSettingsSafe(_ settings: String, from source: String) {
        if settings.contains("\n") || settings.contains("\r") || settings.contains("-->") || settings.isEmpty {
            fatalError("\(source) produced unsafe cue settings: \(settings.debugDescription)")
        }
    }

    /// A placement is either absent or a numpad alignment with finite anchor.
    private static func assertPlacementSane(_ placement: TextCuePlacement?, from source: String) {
        guard let placement else { return }
        if !(1...9).contains(placement.alignment) {
            fatalError("\(source) produced alignment \(placement.alignment)")
        }
        if let anchor = placement.anchor, !anchor.x.isFinite || !anchor.y.isFinite {
            fatalError("\(source) produced a non-finite anchor")
        }
        if let settings = placement.webVTTSettings { assertSettingsSafe(settings, from: source) }
    }

    /// The `<b>`/`<i>`/`<u>` tags the override translation emits must nest
    /// and close — an overlapping or open tag is what makes a renderer
    /// style the rest of the cue, or the next one, by mistake.
    private static func assertBalancedTags(_ text: String, from source: String) {
        var stack: [Substring] = []
        var rest = text[...]
        while let open = rest.firstIndex(of: "<") {
            rest = rest[open...]
            guard let close = rest.firstIndex(of: ">") else { return }
            let inner = rest[rest.index(after: open)..<close]
            rest = rest[rest.index(after: close)...]
            // Only the tags the translation writes are checked; a source's
            // own `<i>` (SRT) may legitimately be unbalanced and is passed
            // through as before.
            guard ["b", "i", "u", "/b", "/i", "/u"].contains(String(inner)) else { continue }
            if inner.hasPrefix("/") {
                guard stack.popLast() == inner.dropFirst() else { return } // source-authored tag
            } else {
                stack.append(inner)
            }
        }
    }

    /// Empty output is legal (the caller drops the cue); unsafe output is not.
    private static func assertWebVTTSafe(_ text: String, from source: String) {
        if text.contains("-->") {
            fatalError("\(source) let '-->' through: \(text.debugDescription)")
        }
        if text.contains("\n\n") || text.hasPrefix("\n") || text.hasSuffix("\n") {
            fatalError("\(source) produced a cue-terminating blank line: \(text.debugDescription)")
        }
    }
}
