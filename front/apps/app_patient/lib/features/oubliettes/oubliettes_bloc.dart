import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

class OublietteItem extends Equatable {
  final String id;
  final String title;
  final DateTime seenAt;

  const OublietteItem({
    required this.id,
    required this.title,
    required this.seenAt,
  });

  @override
  List<Object?> get props => [id, title, seenAt];
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

sealed class OubliettesEvent extends Equatable {
  const OubliettesEvent();

  @override
  List<Object?> get props => [];
}

final class OubliettesLoadRequested extends OubliettesEvent {
  const OubliettesLoadRequested();
}

final class OubliettesDocumentRequested extends OubliettesEvent {
  final String documentId;

  const OubliettesDocumentRequested(this.documentId);

  @override
  List<Object?> get props => [documentId];
}

// ---------------------------------------------------------------------------
// States
// ---------------------------------------------------------------------------

sealed class OubliettesState extends Equatable {
  const OubliettesState();

  @override
  List<Object?> get props => [];
}

final class OubliettesInitial extends OubliettesState {
  const OubliettesInitial();
}

final class OubliettesLoading extends OubliettesState {
  const OubliettesLoading();
}

final class OubliettesEmpty extends OubliettesState {
  const OubliettesEmpty();
}

final class OubliettesLoaded extends OubliettesState {
  final List<OublietteItem> items;

  const OubliettesLoaded(this.items);

  @override
  List<Object?> get props => [items];
}

final class OubliettesError extends OubliettesState {
  final String message;

  const OubliettesError(this.message);

  @override
  List<Object?> get props => [message];
}

/// Émis ponctuellement quand l'URL signée d'une carte est prête à ouvrir —
/// capté par un `BlocListener` qui relance ensuite `OubliettesLoadRequested`
/// pour restaurer la liste (même pattern que
/// `DocumentsBloc._onDownloadRequested` / `PrescriptionsCubit.openDocument`).
final class OubliettesDocumentReady extends OubliettesState {
  final String url;

  const OubliettesDocumentReady(this.url);

  @override
  List<Object?> get props => [url];
}

final class OubliettesDocumentError extends OubliettesState {
  final String message;

  const OubliettesDocumentError(this.message);

  @override
  List<Object?> get props => [message];
}

// ---------------------------------------------------------------------------
// BLoC
// ---------------------------------------------------------------------------

class OubliettesBloc extends Bloc<OubliettesEvent, OubliettesState>
    with SafeEmitMixin<OubliettesState> {
  OubliettesBloc({
    required GetDocumentsUseCase getDocuments,
    required GetDocumentSignedUrlUseCase getDocumentSignedUrl,
  })  : _getDocuments = getDocuments,
        _getDocumentSignedUrl = getDocumentSignedUrl,
        super(const OubliettesInitial()) {
    on<OubliettesLoadRequested>(_onLoad);
    on<OubliettesDocumentRequested>(_onDocumentRequested);
  }

  final GetDocumentsUseCase _getDocuments;
  final GetDocumentSignedUrlUseCase _getDocumentSignedUrl;

  /// Nombre de documents récents affichés dans les oubliettes.
  static const _recentLimit = 10;

  Future<void> _onLoad(
    OubliettesLoadRequested event,
    Emitter<OubliettesState> emit,
  ) async {
    emit(const OubliettesLoading());
    try {
      // Documents récents du coffre-fort : une seule page de _recentLimit
      // documents (GET /v1/documents?limit=10, tri date desc côté API).
      final result = await _getDocuments(limit: _recentLimit);
      result.fold(
        (failure) => safeEmit(OubliettesError(failure.message)),
        (documents) {
          if (documents.isEmpty) {
            safeEmit(const OubliettesEmpty());
            return;
          }
          final items = documents
              .map((d) => OublietteItem(
                    id: d.id,
                    title: _title(d),
                    seenAt: d.createdAt,
                  ))
              .toList();
          safeEmit(OubliettesLoaded(items));
        },
      );
    } catch (_) {
      safeEmit(const OubliettesError('Erreur lors du chargement.'));
    }
  }

  Future<void> _onDocumentRequested(
    OubliettesDocumentRequested event,
    Emitter<OubliettesState> emit,
  ) async {
    try {
      final result = await _getDocumentSignedUrl(event.documentId);
      result.fold(
        (failure) => safeEmit(OubliettesDocumentError(failure.message)),
        (url) => safeEmit(OubliettesDocumentReady(url)),
      );
    } catch (_) {
      safeEmit(const OubliettesDocumentError('Erreur de téléchargement.'));
    }
  }

  // Titre lisible pour le patient : jamais le nom de fichier technique
  // (souvent un UUID généré par la chaîne d'ingestion, ex.
  // « ordonnance-<uuid>.pdf », indiscernable des autres) — composé à partir
  // de la catégorie et de la date de dépôt, comme sur l'écran documents
  // (#6527).
  static String _title(Document d) =>
      '${_categoryLabel(d.category)} du ${_formatShortDate(d.createdAt)}';
}

const _shortMonthsFr = [
  'janv.',
  'févr.',
  'mars',
  'avr.',
  'mai',
  'juin',
  'juil.',
  'août',
  'sept.',
  'oct.',
  'nov.',
  'déc.',
];

String _formatShortDate(DateTime date) =>
    '${date.day} ${_shortMonthsFr[date.month - 1]}';

String _categoryLabel(DocumentCategory category) {
  switch (category) {
    case DocumentCategory.quote:
      return 'Devis';
    case DocumentCategory.invoice:
      return 'Facture';
    case DocumentCategory.prescription:
      return 'Ordonnance';
    case DocumentCategory.xray:
      return 'Radio';
    case DocumentCategory.cbct:
      return 'CBCT';
    case DocumentCategory.photo:
      return 'Photo';
    case DocumentCategory.report:
      return 'Compte-rendu';
    case DocumentCategory.consent:
      return 'Consentement';
    case DocumentCategory.instructions:
      return 'Consigne';
    case DocumentCategory.certificate:
      return 'Attestation';
    case DocumentCategory.mutualCard:
      return 'Carte mutuelle';
    case DocumentCategory.vitalCard:
      return 'Carte vitale';
    case DocumentCategory.letter:
      return 'Courrier';
    case DocumentCategory.dmsm:
      return 'DMSM';
    case DocumentCategory.implantPassport:
      return 'Passeport implantaire';
    case DocumentCategory.other:
      return 'Autre';
  }
}
