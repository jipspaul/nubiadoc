import 'package:bloc/bloc.dart';
import 'package:dartz/dartz.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'documents_event.dart';
import 'documents_state.dart';

class DocumentsBloc extends Bloc<DocumentsEvent, DocumentsState>
    with SafeEmitMixin<DocumentsState> {
  final GetDocumentsUseCase _getDocuments;
  final GetDocumentSignedUrlUseCase _getSignedUrl;
  final UploadDocumentUseCase _upload;

  // #8262 : mémorisé depuis le premier `DocumentsLoadRequested` (celui émis
  // à l'ouverture de la page) et réutilisé par les rechargements internes
  // (post-upload/téléchargement) qui n'en précisent pas.
  String? _patientAccount;

  // Taille de page (#8297) : bornée plutôt que de suivre les curseurs
  // jusqu'à épuisement avant le premier rendu — cf. doctrine #8279.
  static const _pageSize = 20;

  // Curseur de la dernière page chargée — mémorisé ici (et non dans l'état)
  // au même titre que [_patientAccount] : détail de chargement interne, pas
  // une information affichée à l'écran.
  String? _cursor;

  DocumentsBloc({
    required GetDocumentsUseCase getDocuments,
    required GetDocumentSignedUrlUseCase getSignedUrl,
    required UploadDocumentUseCase upload,
  })  : _getDocuments = getDocuments,
        _getSignedUrl = getSignedUrl,
        _upload = upload,
        super(const DocumentsInitial()) {
    on<DocumentsLoadRequested>(_onLoadRequested);
    on<DocumentsLoadMoreRequested>(_onLoadMore);
    on<DocumentsCategorySelected>(_onCategorySelected);
    on<DocumentsFilterChanged>(_onFilterChanged);
    on<DocumentsDownloadRequested>(_onDownloadRequested);
    on<DocumentsUploadRequested>(_onUpload);
    on<DocumentsUploadDismissed>(_onUploadDismissed);
  }

  Future<void> _onLoadRequested(
    DocumentsLoadRequested event,
    Emitter<DocumentsState> emit,
  ) async {
    if (event.patientAccount != null) {
      _patientAccount = event.patientAccount;
    }
    emit(const DocumentsLoading());
    final Either<Failure, PagedDocuments> result;
    try {
      result = await _getDocuments.getPage(
        limit: _pageSize,
        patientAccount: _patientAccount,
      );
    } catch (_) {
      safeEmit(const DocumentsError('Erreur de chargement.'));
      return;
    }
    await result.fold(
      (failure) async => safeEmit(DocumentsError(failure.message)),
      (page) async {
        _cursor = page.nextCursor;
        safeEmit(DocumentsLoaded(
          page.documents,
          total: page.total,
          hasMore: page.nextCursor != null,
          categoryCounts: await _loadCategoryCounts(),
          weekCount: await _loadWeekCount(),
        ));
      },
    );
  }

  /// Comptes par catégorie (#8318) — best-effort : un échec ne doit pas
  /// empêcher l'affichage de la liste déjà chargée, seulement réduire les
  /// facettes à la seule puce « Tous » (categoryCounts vide).
  Future<Map<DocumentCategory, int>> _loadCategoryCounts() async {
    try {
      final result = await _getDocuments.categoryCounts(
        patientAccount: _patientAccount,
      );
      return result.fold((_) => const {}, (counts) => counts);
    } catch (_) {
      return const {};
    }
  }

  /// Compteur « ajoutés cette semaine » (#9154) — best-effort, même doctrine
  /// que [_loadCategoryCounts] : un échec ne doit pas empêcher l'affichage
  /// de la liste déjà chargée, seulement laisser l'écran retomber sur un
  /// compte calculé sur les seuls documents en mémoire ([weekCount] `null`).
  Future<int?> _loadWeekCount() async {
    try {
      final result = await _getDocuments.weekCount(
        patientAccount: _patientAccount,
      );
      return result.fold((_) => null, (count) => count);
    } catch (_) {
      return null;
    }
  }

  /// Charge la page suivante (#8297) — déclenché par le défilement proche
  /// du bas de la liste. No-op si une page est déjà en cours de chargement
  /// ou si la dernière page récupérée n'a pas de curseur suivant.
  Future<void> _onLoadMore(
    DocumentsLoadMoreRequested event,
    Emitter<DocumentsState> emit,
  ) async {
    final current = state;
    if (current is! DocumentsLoaded ||
        !current.hasMore ||
        current.isLoadingMore ||
        _cursor == null) {
      return;
    }
    safeEmit(_copyLoaded(current, isLoadingMore: true));
    try {
      final result = await _getDocuments.getPage(
        limit: _pageSize,
        cursor: _cursor,
        patientAccount: _patientAccount,
      );
      result.fold(
        (failure) => safeEmit(_copyLoaded(current, isLoadingMore: false)),
        (page) {
          _cursor = page.nextCursor;
          safeEmit(_copyLoaded(
            current,
            documents: [...current.documents, ...page.documents],
            total: page.total ?? current.total,
            hasMore: page.nextCursor != null,
            isLoadingMore: false,
          ));
        },
      );
    } catch (_) {
      safeEmit(_copyLoaded(current, isLoadingMore: false));
    }
  }

  DocumentsLoaded _copyLoaded(
    DocumentsLoaded source, {
    List<Document>? documents,
    int? total,
    bool? hasMore,
    required bool isLoadingMore,
  }) =>
      DocumentsLoaded(
        documents ?? source.documents,
        activeFilter: source.activeFilter,
        pendingUpload: source.pendingUpload,
        total: total ?? source.total,
        hasMore: hasMore ?? source.hasMore,
        isLoadingMore: isLoadingMore,
        categoryCounts: source.categoryCounts,
        weekCount: source.weekCount,
        categoryDocuments: source.categoryDocuments,
        categoryError: source.categoryError,
      );

  Future<void> _onCategorySelected(
    DocumentsCategorySelected event,
    Emitter<DocumentsState> emit,
  ) async {
    final current = state;
    if (current is DocumentsLoaded) {
      emit(DocumentsLoaded(
        current.documents,
        activeFilter: event.category,
        pendingUpload: current.pendingUpload,
        total: current.total,
        hasMore: current.hasMore,
        isLoadingMore: current.isLoadingMore,
        categoryCounts: current.categoryCounts,
        weekCount: current.weekCount,
      ));
    }
  }

  /// `#8363` : une puce de catégorie filtre le coffre-fort ENTIER côté
  /// serveur ([GetDocumentsUseCase.call]), pas la seule page déjà chargée
  /// en mémoire ([DocumentsLoaded.documents], bornée depuis #8297) — sans
  /// quoi une catégorie absente de cette page (ex. CBCT, hors des 20
  /// documents les plus récents) s'affiche vide alors que la puce elle-même
  /// annonce un compte serveur non nul (#8318).
  Future<void> _onFilterChanged(
    DocumentsFilterChanged event,
    Emitter<DocumentsState> emit,
  ) async {
    final current = state;
    if (current is! DocumentsLoaded) return;
    final category = event.category;
    if (category == null) {
      safeEmit(DocumentsLoaded(
        current.documents,
        pendingUpload: current.pendingUpload,
        total: current.total,
        hasMore: current.hasMore,
        isLoadingMore: current.isLoadingMore,
        categoryCounts: current.categoryCounts,
        weekCount: current.weekCount,
      ));
      return;
    }
    safeEmit(DocumentsLoaded(
      current.documents,
      activeFilter: category,
      pendingUpload: current.pendingUpload,
      total: current.total,
      hasMore: current.hasMore,
      isLoadingMore: current.isLoadingMore,
      categoryCounts: current.categoryCounts,
      weekCount: current.weekCount,
      isLoadingCategory: true,
    ));
    // #8393 : un échec (500, coupure réseau…) ne doit jamais se confondre
    // avec une catégorie réellement vide — [categoryDocuments] reste `null`
    // et le message d'échec est porté par [categoryError] plutôt que jeté,
    // pour que l'écran affiche une erreur relançable au lieu de prétendre
    // que la catégorie n'a aucun document.
    List<Document>? categoryDocuments;
    String? categoryError;
    try {
      final result = await _getDocuments(
        category: category,
        patientAccount: _patientAccount,
      );
      result.fold(
        (failure) => categoryError = failure.message,
        (docs) => categoryDocuments = docs,
      );
    } catch (_) {
      categoryError = 'Erreur de chargement.';
    }
    // Un changement de filtre plus récent a pu survenir pendant l'attente —
    // ne pas écraser son résultat avec une réponse devenue obsolète.
    final latest = state;
    if (latest is! DocumentsLoaded || latest.activeFilter != category) return;
    safeEmit(DocumentsLoaded(
      latest.documents,
      activeFilter: category,
      pendingUpload: latest.pendingUpload,
      total: latest.total,
      hasMore: latest.hasMore,
      isLoadingMore: latest.isLoadingMore,
      categoryCounts: latest.categoryCounts,
      weekCount: latest.weekCount,
      categoryDocuments: categoryDocuments,
      categoryError: categoryError,
    ));
  }

  Future<void> _onDownloadRequested(
    DocumentsDownloadRequested event,
    Emitter<DocumentsState> emit,
  ) async {
    try {
      final result = await _getSignedUrl(event.documentId);
      result.fold(
        (failure) => safeEmit(DocumentsDownloadError(failure.message)),
        (url) => safeEmit(
          DocumentsDownloadReady(documentId: event.documentId, url: url),
        ),
      );
    } catch (_) {
      safeEmit(const DocumentsDownloadError('Erreur de téléchargement.'));
    }
  }

  Future<void> _onUpload(
    DocumentsUploadRequested event,
    Emitter<DocumentsState> emit,
  ) async {
    final current = state;
    final documents =
        current is DocumentsLoaded ? current.documents : const <Document>[];
    final activeFilter = current is DocumentsLoaded ? current.activeFilter : null;
    final total = current is DocumentsLoaded ? current.total : null;
    final hasMore = current is DocumentsLoaded ? current.hasMore : false;
    final categoryCounts =
        current is DocumentsLoaded ? current.categoryCounts : const <DocumentCategory, int>{};
    final weekCount = current is DocumentsLoaded ? current.weekCount : null;
    final pending =
        PendingUpload(filename: event.filename, category: event.category);

    emit(
      DocumentsLoaded(
        documents,
        activeFilter: activeFilter,
        pendingUpload: pending,
        total: total,
        hasMore: hasMore,
        categoryCounts: categoryCounts,
        weekCount: weekCount,
      ),
    );
    try {
      final result = await _upload(
        bytes: event.bytes,
        filename: event.filename,
        mimeType: event.mimeType,
        category: event.category,
        patientAccount: _patientAccount,
      );
      result.fold(
        (failure) => safeEmit(
          DocumentsLoaded(
            documents,
            activeFilter: activeFilter,
            pendingUpload: pending.asFailed(failure.message),
            total: total,
            hasMore: hasMore,
            categoryCounts: categoryCounts,
            weekCount: weekCount,
          ),
        ),
        // Le document vient d'être créé — il tombe par construction dans la
        // fenêtre « cette semaine » (#9154), symétrique à l'incrément de
        // categoryCounts juste en dessous.
        (doc) => safeEmit(
          DocumentsLoaded(
            [doc, ...documents],
            activeFilter: activeFilter,
            total: total != null ? total + 1 : null,
            hasMore: hasMore,
            categoryCounts: {
              ...categoryCounts,
              doc.category: (categoryCounts[doc.category] ?? 0) + 1,
            },
            weekCount: weekCount != null ? weekCount + 1 : null,
          ),
        ),
      );
    } catch (_) {
      safeEmit(
        DocumentsLoaded(
          documents,
          activeFilter: activeFilter,
          pendingUpload: pending.asFailed('Erreur d\'envoi.'),
          total: total,
          hasMore: hasMore,
          categoryCounts: categoryCounts,
          weekCount: weekCount,
        ),
      );
    }
  }

  Future<void> _onUploadDismissed(
    DocumentsUploadDismissed event,
    Emitter<DocumentsState> emit,
  ) async {
    final current = state;
    if (current is DocumentsLoaded) {
      safeEmit(DocumentsLoaded(
        current.documents,
        activeFilter: current.activeFilter,
        total: current.total,
        hasMore: current.hasMore,
        categoryCounts: current.categoryCounts,
        weekCount: current.weekCount,
      ));
    }
  }
}
