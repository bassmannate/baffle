// Pure-Dart abstract USB-MIDI transport interface and M-Vave port hint matching.
//
// Platform-specific native MIDI bridges (Linux ALSA RawMIDI, Windows WinMM,
// Android MidiManager) will implement [MvaveMidiTransport] in Milestone 5C-2.

import 'dart:typed_data';

/// Describes a discovered MIDI input or output port.
class MidiPortInfo {
  const MidiPortInfo({
    required this.id,
    required this.name,
    this.isInput = false,
    this.isOutput = false,
  });

  /// Stable platform-specific port identifier (e.g., `hw:1,0,0` or WinMM index).
  final String id;

  /// Human-readable MIDI port name (e.g., `SINCO MIDI 1`, `USB-Midi 0`).
  final String name;

  /// True when this port can receive MIDI messages from hardware.
  final bool isInput;

  /// True when this port can send MIDI messages to hardware.
  final bool isOutput;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MidiPortInfo &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          name == other.name &&
          isInput == other.isInput &&
          isOutput == other.isOutput;

  @override
  int get hashCode => Object.hash(id, name, isInput, isOutput);

  @override
  String toString() => 'MidiPortInfo(id: $id, name: $name)';
}

/// Hint matcher that identifies and prioritizes likely M-Vave IR Box USB-MIDI
/// ports (`SINCO` on Linux ALSA, `USB-Midi` on Windows WinMM, plus common
/// `IR-Box` / `M-Vave` device names) while preserving all ports for explicit
/// manual selection.
abstract final class MvavePortMatcher {
  /// Case-insensitive substring hints ordered by specificity.
  static const List<String> defaultPortHints = <String>[
    'sinco',
    'ir-box',
    'ir box',
    'm-vave',
    'mvave',
    'usb-midi',
  ];

  /// Returns true when [portName] matches a known M-Vave IR Box port name hint.
  static bool isLikelyMvavePortName(String portName) {
    return scorePortName(portName) > 0;
  }

  /// Scores [portName] by match priority (`2` for `SINCO`, `IR-Box`, `IR Box`,
  /// `M-Vave`, or `MVAVE`; `1` for `USB-Midi`; `0` for unrelated ports).
  static int scorePortName(String portName) {
    final lower = portName.toLowerCase();
    if (lower.contains('sinco') ||
        lower.contains('ir-box') ||
        lower.contains('ir box') ||
        lower.contains('m-vave') ||
        lower.contains('mvave')) {
      return 2;
    }
    if (lower.contains('usb-midi')) {
      return 1;
    }
    return 0;
  }

  /// Returns a new list with likely M-Vave ports sorted first while preserving
  /// relative discovery order within each priority tier.
  static List<MidiPortInfo> prioritizePorts(List<MidiPortInfo> ports) {
    final indexed = ports.asMap().entries.toList();
    indexed.sort((a, b) {
      final scoreCmp =
          scorePortName(b.value.name).compareTo(scorePortName(a.value.name));
      if (scoreCmp != 0) {
        return scoreCmp;
      }
      return a.key.compareTo(b.key);
    });
    return indexed.map((e) => e.value).toList(growable: false);
  }

  /// Returns the highest-priority likely M-Vave port from [ports], or `null`
  /// when no port matches known M-Vave hints.
  static MidiPortInfo? findRecommendedPort(List<MidiPortInfo> ports) {
    MidiPortInfo? best;
    int bestScore = 0;
    for (final port in ports) {
      final score = scorePortName(port.name);
      if (score > bestScore) {
        bestScore = score;
        best = port;
      }
    }
    return best;
  }

  /// Selects a port from [ports] honoring an explicit manual [portIdOrName]
  /// (exact ID, exact name, or case-insensitive substring) when provided, or
  /// falling back to [findRecommendedPort].
  static MidiPortInfo? selectPort(
    List<MidiPortInfo> ports, {
    String? portIdOrName,
  }) {
    if (portIdOrName != null && portIdOrName.trim().isNotEmpty) {
      final query = portIdOrName.trim();
      for (final port in ports) {
        if (port.id == query || port.name == query) {
          return port;
        }
      }
      final lower = query.toLowerCase();
      for (final port in ports) {
        if (port.id.toLowerCase() == lower ||
            port.name.toLowerCase().contains(lower)) {
          return port;
        }
      }
      return null;
    }
    return findRecommendedPort(ports);
  }
}

/// Abstract bidirectional USB-MIDI SysEx transport for M-Vave IR Box devices.
///
/// Implementations handle OS port enumeration, opening/closing, sending
/// complete SysEx frames (`F0 ... F7`), and awaiting incoming MIDI/SysEx
/// messages with a timeout.
abstract class MvaveMidiTransport {
  /// Whether input and output MIDI ports are currently open.
  bool get isOpen;

  /// Currently opened input port, or `null` when closed.
  MidiPortInfo? get activeInputPort;

  /// Currently opened output port, or `null` when closed.
  MidiPortInfo? get activeOutputPort;

  /// Enumerates available MIDI input ports.
  Future<List<MidiPortInfo>> listInputPorts();

  /// Enumerates available MIDI output ports.
  Future<List<MidiPortInfo>> listOutputPorts();

  /// Opens a bidirectional MIDI session on [inputPort] and [outputPort].
  Future<void> open({
    required MidiPortInfo inputPort,
    required MidiPortInfo outputPort,
  });

  /// Closes the active MIDI ports and releases OS handles.
  Future<void> close();

  /// Transmits a complete MIDI SysEx message (`F0 ... F7`).
  Future<void> sendSysEx(Uint8List sysexMessage);

  /// Waits for the next incoming MIDI/SysEx message up to [timeout].
  ///
  /// Throws [MvaveTimeoutException] if no message arrives before [timeout].
  Future<Uint8List> receiveSysEx({required Duration timeout});
}

