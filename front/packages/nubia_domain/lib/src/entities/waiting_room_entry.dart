import 'package:equatable/equatable.dart';

/// Patient en salle d'attente.
/// Source : GET /v1/cabinet/waiting-room
class WaitingRoomEntry extends Equatable {
  final String id;
  final String cabinetId;
  final String patientId;
  final String patientName;
  final String? appointmentId;
  final DateTime arrivedAt;
  final int? estimatedWaitMinutes;

  /// `checked_in` (en salle d'attente) ou `in_consultation` (au fauteuil) —
  /// cf. `api/src/scheduling.rs` (#6636 : jamais parsé, pastille figée).
  final String? status;

  /// Motif admin du RDV (ex. "Détartrage") — pas de motif clinique (#5172).
  final String? reason;

  /// Motif du RDV pour anticiper l'acte en un coup d'œil (ex. "Pose de
  /// couronne", "Contrôle annuel") — distinct de [reason] (#5029).
  final String? appointmentReason;
  final DateTime? appointmentTime;

  /// Praticien attendu (#5168) — `null` quand l'urgence n'est pas encore
  /// attribuée (cf. [appointmentId]).
  final String? practitionerId;
  final String? practitionerName;

  /// Heure prévue du RDV (pour calculer le retard sur le planning, #5031).
  final DateTime? scheduledAt;

  /// Horodatage réel de l'appel (`appointment.called_at`, posé par
  /// `POST .../call-next`) — distinct de [arrivedAt] (arrivée en salle) et
  /// de l'heure prévue ([appointmentTime]). `null` tant que le patient n'a
  /// pas été appelé — alimente « Retard sur le planning » (#8182).
  final DateTime? calledAt;

  /// Alerte clinique affichable (ex. « Allergie pénicilline ») — n'est
  /// jointe que sur la tête de file une fois celle-ci résolue (#8782,
  /// jumeau de #7962 côté hero « Patient suivant » du tableau de bord) :
  /// jamais présente sur les autres entrées, pour ne pas multiplier les
  /// appels au dossier médical sur une file de plusieurs patients.
  final String? allergyLabel;

  /// Dernière visite du patient qui attend — même jointure que
  /// [allergyLabel], réservée à la tête de file.
  final DateTime? lastVisitAt;

  const WaitingRoomEntry({
    required this.id,
    required this.cabinetId,
    required this.patientId,
    required this.patientName,
    this.appointmentId,
    required this.arrivedAt,
    this.estimatedWaitMinutes,
    this.status,
    this.reason,
    this.appointmentReason,
    this.appointmentTime,
    this.practitionerId,
    this.practitionerName,
    this.scheduledAt,
    this.calledAt,
    this.allergyLabel,
    this.lastVisitAt,
  });

  WaitingRoomEntry copyWith({String? allergyLabel, DateTime? lastVisitAt}) =>
      WaitingRoomEntry(
        id: id,
        cabinetId: cabinetId,
        patientId: patientId,
        patientName: patientName,
        appointmentId: appointmentId,
        arrivedAt: arrivedAt,
        estimatedWaitMinutes: estimatedWaitMinutes,
        status: status,
        reason: reason,
        appointmentReason: appointmentReason,
        appointmentTime: appointmentTime,
        practitionerId: practitionerId,
        practitionerName: practitionerName,
        scheduledAt: scheduledAt,
        calledAt: calledAt,
        allergyLabel: allergyLabel ?? this.allergyLabel,
        lastVisitAt: lastVisitAt ?? this.lastVisitAt,
      );

  /// Une fois le patient appelé ([calledAt] renseigné), l'attente est
  /// terminée et se fige sur sa valeur réelle (`calledAt - arrivedAt`) —
  /// sinon elle continue de courir indéfiniment pour quelqu'un qui n'attend
  /// plus (#8980, jumeau de la doctrine [isWaiting] posée par #6708).
  Duration get waitSoFar => (calledAt ?? DateTime.now()).difference(arrivedAt);

  /// `true` sauf si le statut vaut explicitement `in_consultation` (déjà au
  /// fauteuil, n'attend plus) — cf. #6708. `status` absent (avant #6636, ou
  /// valeur inattendue) est traité comme « en attente », par prudence.
  bool get isWaiting => status != 'in_consultation';

  @override
  List<Object?> get props => [id];
}
