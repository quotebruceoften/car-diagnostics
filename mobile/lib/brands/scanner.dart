import 'dart:typed_data';

import '../core/errors.dart';
import '../core/hex.dart';
import '../core/obd/dtc.dart';
import '../core/transport/transport.dart';
import '../core/uds/uds_client.dart';
import 'brand.dart';

/// Every way of clearing a module's faults was refused; the message lists each.
class ClearRefusedException extends CarDiagException {
  ClearRefusedException(super.message);
}

class ModuleInfo {
  ModuleInfo(this.def, {required this.present, this.identification = const {}, this.dtcs, this.coding, this.error});

  final ModuleDef def;
  final bool present;
  final Map<int, Uint8List> identification;

  /// null when fault codes could not be read.
  final List<Dtc>? dtcs;

  /// The module's current coding; null when the make has no coding or the module doesn't report it.
  final Uint8List? coding;
  final String? error;

  bool get codable => coding != null && coding!.isNotEmpty;

  String? text(int did) {
    final v = identification[did];
    return v == null ? null : formatDidValue(v);
  }

  String get partNumber => text(0xF187) ?? '';
  String get systemName => text(0xF197) ?? '';
}

/// Finds which of a brand's modules are fitted and reads their fault codes.
class ModuleScanner {
  ModuleScanner(this.transport, this.brand);

  final Transport transport;
  final Brand brand;

  UdsClient client(ModuleDef m) => UdsClient(transport, m.txId, rxId: m.rxId);

  /// Erases a module's fault memory. Returns how, for the log.
  ///
  /// Not every module takes the standard UDS clear (0x14) as it is: the
  /// owner's engine answers "service not supported". Then it is tried in the
  /// extended session, and for the engine and gearbox (OBD addresses
  /// 0x7E0-0x7E7) with the OBD clear (mode 04), which VW engines apply to
  /// their whole fault memory.
  Future<String> clearFaults(ModuleDef m) async {
    final uds = client(m);
    final steps = <String>[];
    String why(Object e) => e is NegativeResponseException
        ? '${nrcNames[e.nrc] ?? 'refused'} (NRC 0x${e.nrc.toRadixString(16).toUpperCase().padLeft(2, '0')})'
        : '$e';
    try {
      await uds.clearDtcs();
      return 'standard clear';
    } on NegativeResponseException catch (first) {
      if (!const {0x11, 0x12, 0x22, 0x7F}.contains(first.nrc)) rethrow;
      steps.add('standard clear: ${why(first)}');
    }
    try {
      await uds.diagnosticSessionControl(extendedSession);
      steps.add('extended session: opened');
      try {
        await uds.clearDtcs();
        return 'standard clear in the extended session';
      } on CarDiagException catch (e) {
        steps.add('clear in extended session: ${why(e)}');
      }
    } on CarDiagException catch (e) {
      steps.add('extended session: ${why(e)}');
    } finally {
      try {
        await uds.diagnosticSessionControl(defaultSession);
      } on CarDiagException {
        // It returns to its normal session by itself.
      }
    }
    if (m.txId >= 0x7E0 && m.txId <= 0x7E7) {
      // Sent to every OBD module (0x7DF), as OBD clears are meant to be: the
      // owner's engine refuses one sent to it alone with "conditions not
      // correct". This also clears the OBD codes of the gearbox.
      try {
        final replies = [
          for (final r in await transport.send(obdBroadcastId, const [0x04]))
            if (r.rxId == m.rxId) r,
        ];
        if (replies.any((r) => r.data.isNotEmpty && r.data[0] == 0x44)) return 'OBD clear (mode 04)';
        final refusal = replies.where((r) => r.data.length >= 3 && r.data[0] == 0x7F).firstOrNull;
        steps.add(
          refusal != null
              ? 'OBD clear: ${why(NegativeResponseException(0x04, refusal.data[2]))}'
              : 'OBD clear: no reply',
        );
      } on CarDiagException catch (e) {
        steps.add('OBD clear: ${why(e)}');
      }
    }
    throw ClearRefusedException('${m.name} would not clear. Tried: ${steps.join('; ')}.');
  }

  /// Probes one module. With [full], reads every identification DID.
  Future<ModuleInfo> probe(ModuleDef m, {bool full = false}) async {
    final uds = client(m);
    final ident = <int, Uint8List>{};
    try {
      ident[brand.partNumberDid] = await uds.readDataByIdentifier(brand.partNumberDid);
    } on NoResponseException {
      return ModuleInfo(m, present: false);
    } on NegativeResponseException {
      // It answered, so it's there; it just doesn't report a part number.
    } on CarDiagException catch (e) {
      return ModuleInfo(m, present: false, error: e.message);
    }
    final dids = full ? brand.identificationDids.keys : const [0xF197];
    ident.addAll(await uds.readMany(dids.where((d) => !ident.containsKey(d))));
    List<Dtc>? dtcs;
    String? error;
    try {
      dtcs = [for (final d in await uds.readDtcs()) brand.resolveModuleDtc(m, d)];
    } on CarDiagException catch (e) {
      error = e.message;
    }
    Uint8List? coding;
    final codingDid = brand.codingDidFor(m);
    if (codingDid != null) {
      try {
        coding = await uds.readDataByIdentifier(codingDid);
      } on CarDiagException {
        coding = null; // not codable this way
      }
    }
    return ModuleInfo(m, present: true, identification: ident, dtcs: dtcs, coding: coding, error: error);
  }

  /// Probes every module of the brand, yielding results as they arrive.
  Stream<ModuleInfo> scan() async* {
    for (final m in brand.modules) {
      yield await probe(m);
    }
  }
}
