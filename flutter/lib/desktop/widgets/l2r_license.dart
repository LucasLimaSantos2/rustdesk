// L2Remote: licença de técnico.
// Sem licença o programa só recebe acesso. Com licença ativa, libera Conectar.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../models/platform_model.dart';

class L2rLicense {
  static final enabled = false.obs;
  static final licensed = true.obs;
  static final tech = ''.obs;
  static final key = ''.obs;
  static final expires = 0.obs;
  static final error = ''.obs;
  static Timer? _timer;

  static Future<Map<String, dynamic>> _status(bool refresh) async {
    try {
      final s = await bind.mainLicStatus(refresh: refresh);
      return jsonDecode(s) as Map<String, dynamic>;
    } catch (_) {
      return {'enabled': false, 'licensed': true};
    }
  }

  static Future<void> load({bool refresh = false}) async {
    final m = await _status(refresh);
    enabled.value = m['enabled'] == true;
    licensed.value = m['licensed'] == true;
    tech.value = (m['tech'] ?? '').toString();
    key.value = (m['key'] ?? '').toString();
    expires.value = (m['expires'] ?? 0) as int;
    error.value = (m['error'] ?? '').toString();
  }

  /// Carrega a situação e revalida de hora em hora (o servidor só é
  /// consultado quando a última checagem passou de 6 horas).
  static void init() {
    load(refresh: true);
    _timer ??= Timer.periodic(
        const Duration(hours: 1), (_) => load(refresh: true));
  }

  /// Chamado antes de abrir qualquer conexão. Lê o estado na hora, para
  /// funcionar também em janelas que não passaram por [init].
  static Future<bool> ensureLicensed() async {
    final m = await _status(false);
    if (m['enabled'] != true || m['licensed'] == true) return true;
    showToast(
        'Para controlar outros PCs, ative sua licença de técnico na tela inicial.');
    return false;
  }

  static String expiresText() {
    if (expires.value == 0) return 'sem vencimento';
    final d = DateTime.fromMillisecondsSinceEpoch(expires.value * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return 'válida até ${two(d.day)}/${two(d.month)}/${d.year}';
  }
}

/// Cartão mostrado no lugar do campo de ID enquanto não há licença ativa.
class L2rActivateCard extends StatefulWidget {
  const L2rActivateCard({Key? key}) : super(key: key);

  @override
  State<L2rActivateCard> createState() => _L2rActivateCardState();
}

class _L2rActivateCardState extends State<L2rActivateCard> {
  final _ctrl = TextEditingController();
  bool _busy = false;
  String _msg = '';

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _activate() async {
    final k = _ctrl.text.trim();
    if (k.isEmpty) return;
    setState(() {
      _busy = true;
      _msg = '';
    });
    final err = await bind.mainLicActivate(key: k);
    await L2rLicense.load();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _msg = err;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final prior = L2rLicense.error.value;
    final shown = _msg.isNotEmpty ? _msg : prior;
    return Container(
      width: 360,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Modo cliente', style: theme.textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            'Este PC pode receber acesso normalmente. Para controlar outros '
            'PCs, ative sua licença de técnico.',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _ctrl,
            enabled: !_busy,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(
              hintText: 'L2R-XXXX-XXXX-XXXX',
              isDense: true,
            ),
            onSubmitted: (_) => _activate(),
          ),
          if (shown.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(shown, style: const TextStyle(color: Colors.red)),
          ],
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: ElevatedButton(
              onPressed: _busy ? null : _activate,
              child: Text(_busy ? 'Ativando...' : 'Ativar licença'),
            ),
          ),
        ],
      ),
    );
  }
}

/// Linha discreta com o técnico licenciado, abaixo do campo de ID.
class L2rLicensedLine extends StatelessWidget {
  const L2rLicensedLine({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      if (!L2rLicense.enabled.value || !L2rLicense.licensed.value) {
        return const SizedBox.shrink();
      }
      final who = L2rLicense.tech.value.isEmpty
          ? 'Licença de técnico ativa'
          : 'Técnico: ${L2rLicense.tech.value}';
      return Row(
        children: [
          const Icon(Icons.verified_user, size: 14, color: Colors.green),
          const SizedBox(width: 6),
          Flexible(
            child: Text('$who · ${L2rLicense.expiresText()}',
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis),
          ),
        ],
      ).marginOnly(top: 4);
    });
  }
}
