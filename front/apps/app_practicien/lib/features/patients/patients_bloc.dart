import 'dart:typed_data';

import 'package:bloc/bloc.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'patients_event.dart';
import 'patients_state.dart';

class PatientsBloc extends Bloc<PatientsEvent, PatientsState>
    with SafeEmitMixin<PatientsState> {
  final ListCabinetPatientsUseCase _list;
  final GetCabinetPatientUseCase _getById;
  final UpdatePatientNotesUseCase _updateNotes;
  final ListPatientNotesUseCase? _listNotes;
  final ListCabinetAppointmentsUseCase? _listAppointments;
  final StartConsultationUseCase? _startConsultation;

  // #8714 : `PatientsLoadRequested` (ouverture de la feuille) et
  // `PatientsSearchChanged` (frappe de l'utilisateur) sont deux handlers
  // distincts — bloc les exécute concurremment, et sur un gros cabinet la
  // pagination complète de l'ouverture (plusieurs allers-retours, plusieurs
  // secondes) peut répondre APRÈS une recherche lancée pendant son
  // déroulement et écraser son résultat. Ce compteur de génération fait
  // qu'une réponse n'est émise que si aucune requête plus récente n'a été
  // lancée depuis.
  int _requestId = 0;

  PatientsBloc({
    required ListCabinetPatientsUseCase listPatients,
    required GetCabinetPatientUseCase getPatient,
    required UpdatePatientNotesUseCase updateNotes,
    ListPatientNotesUseCase? listNotes,
    ListCabinetAppointmentsUseCase? listAppointments,
    StartConsultationUseCase? startConsultation,
  })  : _list = listPatients,
        _getById = getPatient,
        _updateNotes = updateNotes,
        _listNotes = listNotes,
        _listAppointments = listAppointments,
        _startConsultation = startConsultation,
        super(const PatientsInitial()) {
    on<PatientsLoadRequested>(_onLoad);
    on<PatientsSearchChanged>(_onSearch);
    on<PatientsDetailLoadRequested>(_onDetailLoad);
    on<PatientsNotesUpdateRequested>(_onNotesUpdate);
    on<PatientExportPdfRequested>(_onExportPdf);
    on<PatientsStartConsultationRequested>(_onStartConsultation);
  }

  Future<void> _onLoad(
    PatientsLoadRequested event,
    Emitter<PatientsState> emit,
  ) async {
    final requestId = ++_requestId;
    emit(const PatientsLoading());
    try {
      final result = await _list();
      if (requestId != _requestId) return;
      result.fold(
        (failure) => safeEmit(PatientsError(failure.message)),
        (patients) => safeEmit(PatientsLoaded(patients)),
      );
    } catch (_) {
      if (requestId != _requestId) return;
      safeEmit(const PatientsError('Erreur de chargement.'));
    }
  }

  Future<void> _onSearch(
    PatientsSearchChanged event,
    Emitter<PatientsState> emit,
  ) async {
    final requestId = ++_requestId;
    emit(const PatientsLoading());
    try {
      final result = await _list(q: event.query);
      if (requestId != _requestId) return;
      result.fold(
        (failure) => safeEmit(PatientsError(failure.message)),
        (patients) => safeEmit(PatientsLoaded(patients)),
      );
    } catch (_) {
      if (requestId != _requestId) return;
      safeEmit(const PatientsError('Erreur de recherche.'));
    }
  }

  Future<void> _onDetailLoad(
    PatientsDetailLoadRequested event,
    Emitter<PatientsState> emit,
  ) async {
    emit(const PatientsLoading());
    try {
      final result = await _getById(event.id);
      // Historique RDV (#7736) : filtre `patient_id` côté serveur (#5572), pas
      // de lecture de toute la liste cabinet — celle-ci est plafonnée à 200/500
      // (#7223) et tronquerait l'historique d'un patient sur un gros cabinet.
      // Best-effort : un échec laisse l'historique vide sans casser la fiche.
      var appointments = const <CabinetAppointment>[];
      final listAppointments = _listAppointments;
      if (listAppointments != null) {
        try {
          appointments = await _fetchAllAppointments(
            listAppointments,
            event.id,
          );
        } catch (_) {
          appointments = const [];
        }
      }
      if (result.isLeft()) {
        result.fold(
          (failure) => safeEmit(PatientDetailError(failure.message)),
          (_) {},
        );
        return;
      }
      final notesResult = await _fetchNotes(event.id);
      result.fold(
        (_) {},
        (patient) => safeEmit(
          PatientDetailLoaded(
            patient,
            appointments: appointments,
            notes: notesResult.notes,
            notesAccessDenied: notesResult.accessDenied,
          ),
        ),
      );
    } catch (_) {
      safeEmit(const PatientDetailError('Erreur de chargement.'));
    }
  }

  /// Taille de page max acceptée par `GET /v1/cabinet/appointments`
  /// (`api/src/scheduling.rs`, #7223).
  static const _appointmentsPageSize = 500;

  /// Lit tout l'historique RDV d'un patient via le filtre serveur
  /// `patient_id` (#5572), en paginant tant que le serveur renvoie une page
  /// pleine — un patient de gros cabinet peut dépasser une seule page (#7736).
  Future<List<CabinetAppointment>> _fetchAllAppointments(
    ListCabinetAppointmentsUseCase listAppointments,
    String patientId,
  ) async {
    final own = <CabinetAppointment>[];
    var offset = 0;
    while (true) {
      final apptsResult = await listAppointments(
        patientId: patientId,
        limit: _appointmentsPageSize,
        offset: offset,
      );
      final page = apptsResult.fold((_) => const <CabinetAppointment>[], (a) => a);
      own.addAll(page);
      if (page.length < _appointmentsPageSize) break;
      offset += _appointmentsPageSize;
    }
    own.sort((a, b) => b.startsAt.compareTo(a.startsAt));
    return own;
  }

  /// Best-effort (#7560) : une erreur de chargement des notes laisse la
  /// fiche utilisable, section « Notes » simplement vide — même contrat que
  /// l'historique des RDV ci-dessus. Un 403 est distingué (#7567) : la même
  /// garde côté serveur (`api/src/clinical.rs`, absence de relation de soin)
  /// interdit aussi l'écriture, ce n'est pas une panne transitoire.
  Future<({List<PatientNote> notes, bool accessDenied})> _fetchNotes(
    String id,
  ) async {
    final listNotes = _listNotes;
    if (listNotes == null) {
      return (notes: const <PatientNote>[], accessDenied: false);
    }
    try {
      final result = await listNotes(id);
      return result.fold(
        (failure) => (
          notes: const <PatientNote>[],
          accessDenied: failure is ServerFailure && failure.statusCode == 403,
        ),
        (notes) => (notes: notes, accessDenied: false),
      );
    } catch (_) {
      return (notes: const <PatientNote>[], accessDenied: false);
    }
  }

  Future<void> _onNotesUpdate(
    PatientsNotesUpdateRequested event,
    Emitter<PatientsState> emit,
  ) async {
    final current = state;
    if (current is! PatientDetailLoaded) return;
    emit(current.copyWith(notesUpdating: true, clearNotesError: true));
    try {
      final result = await _updateNotes(event.id, event.notes);
      if (result.isLeft()) {
        result.fold(
          (failure) {
            final accessDenied =
                failure is ServerFailure && failure.statusCode == 403;
            safeEmit(current.copyWith(
              notesUpdating: false,
              notesAccessDenied: accessDenied,
              notesError: accessDenied
                  ? "Vous n'avez pas encore suivi ce patient — "
                      "l'ajout de notes n'est pas autorisé."
                  : failure.message,
            ));
          },
          (_) {},
        );
        return;
      }
      final updated = result.fold((_) => current.patient, (patient) => patient);
      final notesResult = await _fetchNotes(event.id);
      safeEmit(current.copyWith(
        patient: updated,
        notesUpdating: false,
        clearNotesError: true,
        notes: notesResult.notes,
        notesAccessDenied: notesResult.accessDenied,
      ));
    } catch (_) {
      safeEmit(current.copyWith(
          notesUpdating: false, notesError: 'Erreur inattendue.'));
    }
  }

  Future<void> _onExportPdf(
    PatientExportPdfRequested event,
    Emitter<PatientsState> emit,
  ) async {
    final current = state;
    if (current is! PatientDetailLoaded) return;
    try {
      final bytes = await _buildPatientPdf(event.patient);
      emit(PatientPdfReady(
        bytes: Uint8List.fromList(bytes),
        filename: 'patient_${event.patient.id}.pdf',
      ));
      // Re-emit current state so the UI stays on the patient detail screen.
      emit(current);
    } catch (_) {
      emit(const PatientExportError('Impossible de générer le PDF.'));
      emit(current);
    }
  }

  Future<void> _onStartConsultation(
    PatientsStartConsultationRequested event,
    Emitter<PatientsState> emit,
  ) async {
    final current = state;
    if (current is! PatientDetailLoaded) return;
    final startConsultation = _startConsultation;
    if (startConsultation == null) return;
    try {
      final result = await startConsultation(event.appointmentId);
      result.fold(
        (failure) {
          emit(PatientConsultationStartError(failure.message));
          emit(current);
        },
        (session) {
          emit(PatientConsultationStarted(session.id));
          emit(current);
        },
      );
    } catch (_) {
      emit(const PatientConsultationStartError('Erreur inattendue.'));
      emit(current);
    }
  }

  static Future<List<int>> _buildPatientPdf(CabinetPatient p) async {
    final doc = pw.Document();
    doc.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.a4,
        build: (_) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Text(
              'Fiche patient',
              style: pw.TextStyle(
                fontSize: 24,
                fontWeight: pw.FontWeight.bold,
              ),
            ),
            pw.SizedBox(height: 16),
            pw.Text('Nom : ${p.fullName}'),
            if (p.birthDate != null)
              pw.Text('Date de naissance : ${_fmt(p.birthDate!)}'),
            if (p.email != null) pw.Text('Email : ${p.email!}'),
            if (p.phone != null) pw.Text('Téléphone : ${p.phone!}'),
            if (p.lastVisitAt != null)
              pw.Text('Dernière visite : ${_fmt(p.lastVisitAt!)}'),
          ],
        ),
      ),
    );
    return doc.save();
  }

  static String _fmt(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
}
