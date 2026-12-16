import 'dart:typed_data';

import '../core/errors.dart';
import '../core/hex.dart';
import '../core/obd/dtc.dart';
import '../core/obd/obd_client.dart';
import '../core/transport/transport.dart';
import '../core/uds/uds_client.dart';
import 'brand.dart';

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
    try {
      await uds.clearDtcs();
      return 'standard clear';
    } on NegativeResponseException catch (first) {
      if (!const {0x11, 0x12, 0x22, 0x7F}.contains(first.nrc)) rethrow;
      try {
        await uds.diagnosticSessionControl(extendedSession);
        await uds.clearDtcs();
        return 'standard clear in the extended session';
      } on CarDiagException {
        // Fall through to the OBD clear, or report the first refusal.
      } finally {
        try {
          await uds.diagnosticSessionControl(defaultSession);
        } on CarDiagException {
          // It returns to its normal session by itself.
        }
      }
      if (m.txId >= 0x7E0 && m.txId <= 0x7E7) {
        final acked = await ObdClient(transport, txId: m.txId).clearDtcs();
        if (acked.isNotEmpty) return 'OBD clear (mode 04)';
      }
      rethrow;
    }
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
