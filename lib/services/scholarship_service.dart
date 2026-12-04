import 'package:supabase_flutter/supabase_flutter.dart';

/// Tipo de bolsa do atleta.
///
/// - [none]: paga a mensalidade normal.
/// - [full]: Bolsa Integral (100%), nao gera mensalidade.
/// - [partial]: Bolsa Parcial, mensalidade com valor proprio.
enum ScholarshipType { none, full, partial }

class AthleteScholarship {
  final String athleteId;
  final String organizationId;
  final ScholarshipType type;
  final double? monthlyValue;
  final String? notes;

  const AthleteScholarship({
    required this.athleteId,
    required this.organizationId,
    required this.type,
    this.monthlyValue,
    this.notes,
  });

  factory AthleteScholarship.fromMap(Map<String, dynamic> map) {
    final rawType = (map['scholarship_type'] ?? '').toString();
    return AthleteScholarship(
      athleteId: map['athlete_id'].toString(),
      organizationId: map['organization_id'].toString(),
      type: rawType == 'full'
          ? ScholarshipType.full
          : rawType == 'partial'
              ? ScholarshipType.partial
              : ScholarshipType.none,
      monthlyValue: map['monthly_value'] == null
          ? null
          : double.tryParse(map['monthly_value'].toString()),
      notes: map['notes']?.toString(),
    );
  }

  bool get isFull => type == ScholarshipType.full;
  bool get isPartial => type == ScholarshipType.partial;

  String get label => ScholarshipService.labelFor(type);
}

/// Bolsas de atletas (tabela athlete_scholarships, somente admin).
class ScholarshipService {
  ScholarshipService({SupabaseClient? client})
      : _client = client ?? Supabase.instance.client;

  final SupabaseClient _client;

  static const String fullLabel = 'Bolsa Integral (100%)';
  static const String partialLabel = 'Bolsa Parcial';
  static const String noneLabel = 'Sem bolsa';

  static String labelFor(ScholarshipType type) {
    switch (type) {
      case ScholarshipType.full:
        return fullLabel;
      case ScholarshipType.partial:
        return partialLabel;
      case ScholarshipType.none:
        return noneLabel;
    }
  }

  /// Bolsas indexadas pelo id do atleta. Retorna mapa vazio se o usuario
  /// nao tiver acesso (RLS) ou se a tabela nao existir.
  Future<Map<String, AthleteScholarship>> fetchAll() async {
    final rows = await _client
        .from('athlete_scholarships')
        .select('athlete_id, organization_id, scholarship_type, monthly_value, notes');
    final result = <String, AthleteScholarship>{};
    for (final row in List<Map<String, dynamic>>.from(rows)) {
      final scholarship = AthleteScholarship.fromMap(row);
      result[scholarship.athleteId] = scholarship;
    }
    return result;
  }

  /// Grava a bolsa do atleta. [ScholarshipType.none] remove a bolsa.
  Future<void> save({
    required String athleteId,
    required String organizationId,
    required ScholarshipType type,
    double? monthlyValue,
  }) async {
    if (type == ScholarshipType.none) {
      await _client
          .from('athlete_scholarships')
          .delete()
          .eq('athlete_id', athleteId)
          .eq('organization_id', organizationId);
      return;
    }

    if (type == ScholarshipType.partial &&
        (monthlyValue == null || monthlyValue <= 0)) {
      throw ArgumentError('Informe o valor da mensalidade da Bolsa Parcial.');
    }

    await _client.from('athlete_scholarships').upsert(
      {
        'athlete_id': athleteId,
        'organization_id': organizationId,
        'scholarship_type': type == ScholarshipType.full ? 'full' : 'partial',
        'monthly_value':
            type == ScholarshipType.partial ? monthlyValue : null,
        'updated_by': _client.auth.currentUser?.id,
      },
      onConflict: 'organization_id,athlete_id',
    );
  }
}
