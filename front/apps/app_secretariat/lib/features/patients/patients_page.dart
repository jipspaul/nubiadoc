import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/app_router.dart';
import 'patients_bloc.dart';
import 'patients_event.dart';
import 'patients_state.dart';

const int _maxDisplayedQueryLength = 40;

/// Tronque une requête de recherche pour l'affichage (#8983) : une saisie
/// adversariale très longue ne doit pas faire déborder le message d'état
/// vide hors de la gouttière de contenu.
String _truncatedQuery(String query) {
  return query.length > _maxDisplayedQueryLength
      ? '${query.substring(0, _maxDisplayedQueryLength)}…'
      : query;
}

/// Écran "Patients" côté secrétariat — liste + fiche administrative.
///
/// Cloisonnement : ZÉRO donnée clinique. Seules les informations
/// administratives (identité, contact, dernière visite) sont exposées.
class PatientsPage extends StatefulWidget {
  const PatientsPage({super.key, this.openPatientId});

  /// Id d'un patient à ouvrir automatiquement (fiche détail) au chargement —
  /// utilisé par la recherche globale (#5579) pour naviguer directement sur
  /// le résultat sélectionné plutôt que la liste seule.
  final String? openPatientId;

  @override
  State<PatientsPage> createState() => _PatientsPageState();
}

class _PatientsPageState extends State<PatientsPage> {
  String _query = '';
  Timer? _debounce;
  bool _openPatientHandled = false;

  /// Id du patient affiché dans le volet latéral (design-v2, #5116) — la
  /// fiche n'est plus une `showModalBottomSheet` mais un panneau persistant
  /// à droite de la liste : sélectionner un autre patient met juste à jour
  /// cet id, sans fermer/rouvrir le panneau.
  String? _selectedPatientId;

  /// Fiche récupérée par id quand la palette ⌘K vise un patient absent de la
  /// page de liste courante (#7024) — `state.patients` seul ne suffit alors
  /// plus à alimenter le volet latéral.
  CabinetPatient? _openPatientFetched;

  /// Focus de la liste (raccourcis ↑/↓/⏎/⌘N) et de la recherche (raccourci
  /// `/`) — maquette design-v2, pied de tableau. Même pattern que
  /// stock_page.dart (#5188) et agenda_page.dart (#5082) : sans focus dans
  /// son sous-arbre, `CallbackShortcuts` ne voit jamais les évènements
  /// clavier (#6558).
  final FocusNode _focusNode = FocusNode(debugLabel: 'patients_list');
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'patients_search');

  /// #9061 — le volet latéral (396px, [_PatientSheet]) peut laisser moins
  /// que `minTotalWidth` à la table à 1280/1440px : le défilement horizontal
  /// de repli existait déjà (#7513) mais sans affordance visible, donc rien
  /// n'indiquait que « Solde »/« Alertes & étiquettes » restaient
  /// atteignables hors cadre. Contrôleur explicite (plutôt que
  /// l'auto-détection de `Scrollbar`) pour cibler sans ambiguïté ce
  /// défilement horizontal, et non le `ListView.builder` vertical imbriqué —
  /// même schéma que `_StockTableState` (`stock_page.dart`, #8178) et
  /// `_railScrollController` (`pro_shell.dart`, #7706/#6642).
  final ScrollController _horizontalController = ScrollController();

  void _selectPatient(String patientId) {
    setState(() => _selectedPatientId = patientId);
  }

  void _closePatientSheet() {
    setState(() => _selectedPatientId = null);
  }

  CabinetPatient? _findPatient(List<CabinetPatient> patients, String? id) {
    if (id == null) return null;
    for (final p in patients) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// Filtres rapides à bascule de la barre d'outils (design-v2, note #5) :
  /// Impayés / Alertes / Sans RDV à venir. Combinés en ET quand plusieurs
  /// sont actifs, appliqués côté client sur `state.patients` — aucun fetch
  /// dédié par filtre.
  final Set<_QuickFilter> _activeFilters = {};

  void _toggleFilter(_QuickFilter filter) {
    setState(() {
      if (!_activeFilters.remove(filter)) _activeFilters.add(filter);
    });
  }

  List<CabinetPatient> _applyFilters(List<CabinetPatient> patients) {
    if (_activeFilters.isEmpty) return patients;
    return patients.where((p) {
      for (final filter in _activeFilters) {
        if (!filter.matches(p)) return false;
      }
      return true;
    }).toList();
  }

  /// Total de patients du cabinet (design-v2, note #7 — « N résultats sur
  /// M »). Capturé sur le dernier chargement non filtré (`_query` vide) :
  /// il n'existe pas d'endpoint de comptage dédié, donc M reste figé sur la
  /// dernière liste complète tant qu'une recherche est en cours.
  int _totalCount = 0;

  @override
  void initState() {
    super.initState();
    context.read<PatientsBloc>().add(const PatientsLoadRequested());
    // `autofocus` seul ne suffit pas ici : la route hôte (ModalRoute) prend
    // le focus initial en premier — demande explicite pour que ↑/↓/⏎/⌘N
    // fonctionnent dès l'affichage de la liste, sans clic préalable (même
    // piège que stock_page.dart:83-85).
    _focusNode.requestFocus();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _focusNode.dispose();
    _searchFocusNode.dispose();
    _horizontalController.dispose();
    super.dispose();
  }

  /// ↑/↓ déplacent la sélection dans la liste, ⏎ ouvre la fiche courante (la
  /// première si aucune n'est encore sélectionnée), `/` focus la recherche —
  /// maquette design-v2, pied de tableau (même pattern que
  /// stock_page.dart et agenda_page.dart, #5082).
  KeyEventResult _handleKey(KeyEvent event, List<CabinetPatient> patients) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.slash) {
      if (!_searchFocusNode.hasFocus) {
        _searchFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (patients.isEmpty) return KeyEventResult.ignored;
    final currentIndex = _selectedPatientId == null
        ? -1
        : patients.indexWhere((p) => p.id == _selectedPatientId);
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        final next = (currentIndex + 1).clamp(0, patients.length - 1);
        _selectPatient(patients[next].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        final prev = currentIndex <= 0 ? 0 : currentIndex - 1;
        _selectPatient(patients[prev].id);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        final index = currentIndex < 0 ? 0 : currentIndex;
        _selectPatient(patients[index].id);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  /// Recherche serveur débattue (#4043) — 350 ms, même délai que les autres
  /// écrans de recherche du monorepo (referring_doctor_search_page.dart,
  /// pharmacy_search_page.dart).
  void _onSearchChanged(String value) {
    setState(() => _query = value);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      context.read<PatientsBloc>().add(PatientsSearchChanged(value));
    });
  }

  Future<void> _onCreate() async {
    final created = await context.push<CabinetPatient>(AppRouter.patientNew);
    if (created != null && context.mounted) {
      context.read<PatientsBloc>().add(const PatientsLoadRequested());
    }
  }

  @override
  Widget build(BuildContext context) {
    // design-v2 (#5121) : le FAB remonte dans la barre d'outils avec son
    // raccourci ⌘N, même pattern que stock_page.dart (#5188).
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true): _onCreate,
        const SingleActivator(LogicalKeyboardKey.keyN, control: true):
            _onCreate,
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(NubiaL10n.patients),
          actions: [
            IconButton(
              tooltip: NubiaL10n.refresh,
              icon: const Icon(Icons.refresh),
              onPressed: () => context
                  .read<PatientsBloc>()
                  .add(const PatientsLoadRequested()),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: NubiaButton(
                key: const Key('patients_new_button'),
                label: 'Nouveau patient',
                icon: Icons.person_add,
                onPressed: _onCreate,
              ),
            ),
            const Padding(
              padding: EdgeInsets.only(right: 16),
              child: NubiaBadge.label(label: '⌘N'),
            ),
          ],
        ),
        body: BlocBuilder<PatientsBloc, PatientsState>(
          builder: (context, state) {
            if (state is PatientsLoaded) {
              if (widget.openPatientId != null && !_openPatientHandled) {
                _openPatientHandled = true;
                CabinetPatient? match;
                for (final p in state.patients) {
                  if (p.id == widget.openPatientId) {
                    match = p;
                    break;
                  }
                }
                if (match != null) {
                  final patientId = match.id;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _selectPatient(patientId);
                  });
                } else {
                  // Patient absent de la page courante — la liste par défaut
                  // n'est ni filtrée ni garantie de le contenir (#7024, la
                  // palette ⌘K vise sa fiche, pas juste la liste). On le
                  // récupère directement par id, même pattern que
                  // `_PatientSheetState._load()` plus bas dans ce fichier.
                  final id = widget.openPatientId!;
                  GetIt.instance<GetCabinetPatientUseCase>()(id).then((
                    result,
                  ) {
                    if (!mounted) return;
                    result.fold((_) {}, (patient) {
                      setState(() {
                        _openPatientFetched = patient;
                        _selectedPatientId = patient.id;
                      });
                    });
                  });
                }
              }
              if (state.patients.isEmpty && _query.isEmpty) {
                return const NubiaEmptyState(
                  icon: Icons.person_outline,
                  title: 'Aucun patient',
                  subtitle: NubiaL10n.noPatients,
                );
              }
              if (_query.isEmpty) {
                _totalCount = state.patients.length;
              }
              final filteredPatients = _applyFilters(state.patients);
              final selectedPatient =
                  _findPatient(state.patients, _selectedPatientId) ??
                  (_openPatientFetched?.id == _selectedPatientId
                      ? _openPatientFetched
                      : null);
              // Le contenu maître (recherche + filtres + tableau) reste un
              // widget à part entière : le volet latéral se contente de
              // l'accompagner dans un `Row` — pas de fusion des deux (design-
              // v2, #5116 — « fiche reste un composant distinct de la liste »).
              final listColumn = Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            focusNode: _searchFocusNode,
                            decoration: const InputDecoration(
                              prefixIcon: Icon(Icons.search),
                              hintText: 'Rechercher un patient',
                            ),
                            onChanged: _onSearchChanged,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Text.rich(
                            TextSpan(
                              children: [
                                TextSpan(
                                  text: '${state.patients.length}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                    color: NubiaColors.n900,
                                  ),
                                ),
                                TextSpan(
                                  text: ' résultats sur $_totalCount',
                                  style: const TextStyle(
                                    color: NubiaColors.n500,
                                  ),
                                ),
                              ],
                            ),
                            key: const Key('patients_search_results_count'),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Wrap(
                      key: const Key('patients_quick_filters'),
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final filter in _QuickFilter.values)
                          _QuickFilterChip(
                            key: Key('patients_quick_filter_${filter.name}'),
                            label: filter.label,
                            count: filter.countIn(state.patients),
                            selected: _activeFilters.contains(filter),
                            icon: filter.icon,
                            iconColor: filter.iconColor,
                            onTap: () => _toggleFilter(filter),
                          ),
                      ],
                    ),
                  ),
                  if (state.patients.isEmpty)
                    Expanded(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 480),
                          child: Text(
                            'Aucun patient ne correspond à « '
                            '${_truncatedQuery(_query)} ».',
                            key: const Key('patients_search_no_results'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ),
                    )
                  else if (filteredPatients.isEmpty)
                    Expanded(
                      child: Center(
                        child: Text(
                          'Aucun patient ne correspond aux filtres '
                          'sélectionnés.',
                          key: const Key('patients_filters_no_results'),
                        ),
                      ),
                    )
                  else
                    Expanded(
                      child: LayoutBuilder(
                        // Le volet latéral fixe (396px, [_PatientSheet]) peut
                        // laisser moins que `minTotalWidth` à cette table
                        // (1280/1440px) : on fait alors défiler la table
                        // horizontalement plutôt que d'écraser la colonne
                        // Patient jusqu'à 0 (#7513, même correctif que
                        // #6579 sur `devis_table.dart`).
                        builder: (context, constraints) {
                          final width =
                              constraints.maxWidth < _PatientColumns.minTotalWidth
                                  ? _PatientColumns.minTotalWidth
                                  : constraints.maxWidth;
                          return Scrollbar(
                            controller: _horizontalController,
                            thumbVisibility: true,
                            notificationPredicate: (notification) =>
                                notification.depth == 0,
                            child: SingleChildScrollView(
                              controller: _horizontalController,
                              scrollDirection: Axis.horizontal,
                              child: SizedBox(
                                width: width,
                                height: constraints.maxHeight,
                                child: Column(
                                  children: [
                                    const PatientsTableHeader(),
                                    Expanded(
                                      child: ListView.builder(
                                        padding:
                                            const EdgeInsets.only(bottom: 16),
                                        itemCount: filteredPatients.length,
                                        itemBuilder: (_, i) {
                                          final rowPatient =
                                              filteredPatients[i];
                                          return PatientTableRow(
                                            patient: rowPatient,
                                            selected: rowPatient.id ==
                                                _selectedPatientId,
                                            onTap: () =>
                                                _selectPatient(rowPatient.id),
                                          );
                                        },
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  const _PatientsKeyboardShortcuts(),
                ],
              );
              return Focus(
                focusNode: _focusNode,
                onKeyEvent: (node, event) =>
                    _handleKey(event, filteredPatients),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: listColumn),
                    if (selectedPatient != null)
                      SizedBox(
                        width: 396,
                        child: _PatientSheet(
                          key: Key('patient_sheet_${selectedPatient.id}'),
                          patient: selectedPatient,
                          onClose: _closePatientSheet,
                        ),
                      ),
                  ],
                ),
              );
            }
            if (state is PatientsError) {
              return NubiaErrorWidget(
                message: state.message,
                onRetry: () => context
                    .read<PatientsBloc>()
                    .add(const PatientsLoadRequested()),
              );
            }
            // PatientsInitial, PatientsLoading
            return const _PatientsSkeleton();
          },
        ),
      ),
    );
  }
}

/// Filtres rapides de la barre d'outils Fiches patients (design-v2, note
/// #5) : Impayés / Alertes / Sans RDV à venir. `matches`/`countIn` lisent
/// exclusivement les champs déjà présents sur [CabinetPatient] (aucun fetch
/// dédié) — `hasActiveAlerts`/`hasUpcomingAppointment` sont désormais
/// renvoyés par `GET /cabinet/patients` (#5970).
enum _QuickFilter {
  unpaid('Impayés'),
  alerts('Alertes'),
  noUpcomingAppointment('Sans RDV à venir');

  const _QuickFilter(this.label);

  final String label;

  IconData? get icon => this == _QuickFilter.unpaid ? Icons.error : null;

  Color? get iconColor =>
      this == _QuickFilter.unpaid ? NubiaColors.dangerFg : null;

  bool matches(CabinetPatient patient) {
    switch (this) {
      case _QuickFilter.unpaid:
        return (patient.balanceDueCents ?? 0) > 0;
      case _QuickFilter.alerts:
        return patient.hasActiveAlerts == true;
      case _QuickFilter.noUpcomingAppointment:
        return patient.hasUpcomingAppointment == false;
    }
  }

  int countIn(List<CabinetPatient> patients) => patients.where(matches).length;
}

/// Puce de filtre rapide à bascule (design-v2, `.fltr`) : libellé + compteur
/// gris tabular-nums, fond `n100` quand actif (`.fc.on`).
class _QuickFilterChip extends StatelessWidget {
  const _QuickFilterChip({
    super.key,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    this.icon,
    this.iconColor,
  });

  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected ? NubiaColors.n100 : Colors.transparent,
      shape: StadiumBorder(
        side: BorderSide(
          color: selected ? NubiaColors.n100 : tokens.borderDefault,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Semantics(
          toggled: selected,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 15, color: iconColor ?? cs.error),
                  const SizedBox(width: 4),
                ],
                Text(label, style: textTheme.bodyMedium),
                const SizedBox(width: 6),
                Text(
                  '$count',
                  style: textTheme.bodyMedium?.copyWith(
                    color: NubiaColors.n500,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Rappel des raccourcis clavier en pied de liste (maquette design-v2,
/// `.foot .kb` — #7539) : les raccourcis ↑/↓/⏎/⌘N existent déjà
/// (`_handleKey`, `CallbackShortcuts`), seul leur affichage manquait,
/// laissant un poste de secrétariat sans moyen de les découvrir. Même
/// pattern que `_AgendaKeyboardShortcuts` (agenda_page.dart, #6417).
class _PatientsKeyboardShortcuts extends StatelessWidget {
  const _PatientsKeyboardShortcuts();

  static const _entries = [
    ('↑ ↓', 'naviguer'),
    ('⏎', 'ouvrir la fiche'),
    ('/', 'rechercher'),
    ('⌘N', 'nouveau'),
  ];

  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const Key('patients_keyboard_shortcuts'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Wrap(
        alignment: WrapAlignment.end,
        spacing: 12,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final entry in _entries)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _PatientsKbdBadge(entry.$1),
                const SizedBox(width: 4),
                Text(
                  entry.$2,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: NubiaColors.n500,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// Pastille façon touche clavier (`.foot .kb b` de la maquette).
class _PatientsKbdBadge extends StatelessWidget {
  const _PatientsKbdBadge(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: NubiaColors.n600,
        ),
      ),
    );
  }
}

/// Formate une date en « jj/mm/aaaa ».
String _formatDate(DateTime dt) => '${dt.day.toString().padLeft(2, '0')}/'
    '${dt.month.toString().padLeft(2, '0')}/'
    '${dt.year}';

/// Largeurs des colonnes du tableau patients (design-v2, note #5) — grille
/// `1fr 214px 116px 108px 176px 34px`, partagée entre [PatientsTableHeader]
/// et [PatientTableRow] pour rester alignées.
class _PatientColumns {
  const _PatientColumns._();

  static const double gap = 16;
  static const double avatarGutter = 40 + 12; // aligné sous l'avatar
  static const double contact = 214;
  static const double lastVisit = 116;
  static const double balance = 108;
  static const double alerts = 176;
  static const double chevron = 20;

  /// Largeur minimale de la colonne Patient (#7513) — sous ce seuil,
  /// l'`Expanded` tombe à 0/négatif : l'en-tête se rend verticalement (une
  /// lettre par ligne) et les noms disparaissent de toutes les lignes. Se
  /// produit quand le volet latéral (396px, [_PatientSheet]) s'ouvre entre
  /// 1280 et ~1520px de largeur de fenêtre — même défaut que celui corrigé
  /// sur le tableau devis (#6579, `devis_table.dart`).
  static const double patientMin = 180;

  /// Largeur minimale de la table entière (colonnes + espaces + padding
  /// horizontal + gouttière avatar, #7513) : en dessous, [PatientsPage]
  /// fait défiler le tableau horizontalement plutôt que d'écraser la
  /// colonne Patient.
  static const double minTotalWidth = avatarGutter +
      patientMin +
      gap +
      contact +
      gap +
      lastVisit +
      gap +
      balance +
      gap +
      alerts +
      gap +
      chevron +
      32;
}

/// En-tête de colonnes du tableau patients (design-v2, note #5).
class PatientsTableHeader extends StatelessWidget {
  const PatientsTableHeader({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final style = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: tokens.textTertiary,
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          const SizedBox(width: _PatientColumns.avatarGutter),
          Expanded(child: Text('Patient', style: style)),
          const SizedBox(width: _PatientColumns.gap),
          SizedBox(
              width: _PatientColumns.contact,
              child: Text('Contact', style: style)),
          const SizedBox(width: _PatientColumns.gap),
          SizedBox(
            width: _PatientColumns.lastVisit,
            child: Text('Dernière visite', style: style),
          ),
          const SizedBox(width: _PatientColumns.gap),
          SizedBox(
            width: _PatientColumns.balance,
            child: Text('Solde', style: style, textAlign: TextAlign.right),
          ),
          const SizedBox(width: _PatientColumns.gap),
          SizedBox(
            width: _PatientColumns.alerts,
            child: Text('Alertes & étiquettes', style: style),
          ),
          const SizedBox(width: _PatientColumns.gap),
          const SizedBox(width: _PatientColumns.chevron),
        ],
      ),
    );
  }
}

/// Contenu de la colonne Contact (design-v2, note #5) : téléphone + email,
/// ou tuteur légal quand renseigné (`GuardianshipLink`, #4091). Aucune
/// donnée clinique — cloisonnement secrétariat.
Widget _contactColumn(BuildContext context, CabinetPatient patient) {
  final textTheme = Theme.of(context).textTheme;
  final cs = Theme.of(context).colorScheme;
  final style = textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);

  final guardians = patient.guardians ?? const [];
  if (guardians.isNotEmpty) {
    return Text(
      'tuteur : ${guardians.first.fullName}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }

  final phone = patient.phone;
  final email = patient.email;
  final hasPhone = phone != null && phone.isNotEmpty;
  final hasEmail = email != null && email.isNotEmpty;
  if (!hasPhone && !hasEmail) return const SizedBox.shrink();

  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (hasPhone)
        Text(
          phone,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: style?.copyWith(fontFeatures: tabularFigures),
        ),
      if (hasEmail) ...[
        if (hasPhone) const SizedBox(height: 2),
        Text(email, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
      ],
    ],
  );
}

/// Âge en années révolues à la date du jour, ou `null` si `birthDate` est
/// dans le futur (donnée incohérente) : jamais d'âge négatif affiché.
int? _ageInYears(DateTime birthDate) {
  final now = DateTime.now();
  if (birthDate.isAfter(now)) return null;
  var age = now.year - birthDate.year;
  if (now.month < birthDate.month ||
      (now.month == birthDate.month && now.day < birthDate.day)) {
    age--;
  }
  return age;
}

/// Ligne du tableau patients (design-v2, note #5) : cinq colonnes alignées
/// — Patient (avatar + nom + naissance/âge), Contact, Dernière visite,
/// Solde (aligné à droite), Alertes & étiquettes — puis le chevron.
class PatientTableRow extends StatelessWidget {
  const PatientTableRow({
    super.key,
    required this.patient,
    this.selected = false,
    this.onTap,
  });

  final CabinetPatient patient;

  /// Ligne surlignée (design-v2, `.row.on`) quand la fiche de ce patient est
  /// ouverte dans le volet latéral — fond `brand50` + accent `brand700` sur
  /// la bordure gauche.
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final birthDate = patient.birthDate;
    final age = birthDate != null ? _ageInYears(birthDate) : null;
    final ageLabel = age != null ? '$age ${age == 1 ? 'an' : 'ans'}' : '—';
    final lastVisitAt = patient.lastVisitAt;
    final balanceCents = patient.balanceDueCents ?? 0;
    final balanceDue = balanceCents > 0;

    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            NubiaAvatar(
              initials: NubiaInitials.of(patient.fullName),
              radius: 20,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    patient.fullName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.titleMedium?.copyWith(
                      color: cs.onSurface,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (birthDate != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      '${_formatDate(birthDate)} · $ageLabel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: tokens.textTertiary,
                        fontFeatures: tabularFigures,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: _PatientColumns.gap),
            SizedBox(
              width: _PatientColumns.contact,
              child: _contactColumn(context, patient),
            ),
            const SizedBox(width: _PatientColumns.gap),
            SizedBox(
              width: _PatientColumns.lastVisit,
              child: Text(
                lastVisitAt != null ? _formatDate(lastVisitAt) : '—',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontFeatures: tabularFigures,
                ),
              ),
            ),
            const SizedBox(width: _PatientColumns.gap),
            SizedBox(
              width: _PatientColumns.balance,
              child: Text(
                NubiaMoney.formatCents(balanceCents),
                textAlign: TextAlign.right,
                style: textTheme.bodyMedium?.copyWith(
                  color: balanceDue ? NubiaColors.dangerFg : NubiaColors.n500,
                  fontWeight: balanceDue ? FontWeight.w600 : FontWeight.w400,
                  fontFeatures: tabularFigures,
                ),
              ),
            ),
            const SizedBox(width: _PatientColumns.gap),
            SizedBox(
              width: _PatientColumns.alerts,
              child: Align(
                alignment: Alignment.centerLeft,
                child: PatientAlertBadge(patient: patient),
              ),
            ),
            const SizedBox(width: _PatientColumns.gap),
            SizedBox(
              width: _PatientColumns.chevron,
              child: const Icon(Icons.chevron_right),
            ),
          ],
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          key: Key('patient_row_${patient.id}'),
          color: selected ? NubiaColors.brand50 : Colors.transparent,
          // `foregroundDecoration` (pas `decoration`) : peint la bordure
          // par-dessus le contenu sans lui ajouter de padding implicite,
          // pour ne pas décaler les colonnes fixes du tableau (cf. #5116).
          foregroundDecoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                color: selected ? NubiaColors.brand700 : Colors.transparent,
                width: 3,
              ),
            ),
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              child: content,
            ),
          ),
        ),
        Divider(height: 1, thickness: 1, color: tokens.borderSubtle),
      ],
    );
  }
}

/// Sévérité d'une pastille d'alerte/étiquette (design-v2, note #2), mappée
/// sur les tokens sémantiques Nubia.
enum _AlertSeverity { danger, warn, info, neutral }

class _AlertPastilleData {
  const _AlertPastilleData(this.label, this.severity);

  final String label;
  final _AlertSeverity severity;
}

/// Pastilles d'alerte/étiquette accueil (#4093/#4094, design-v2 note #2) :
/// remplace l'ancien `Tooltip` sur icône, dont le contenu n'apparaissait
/// qu'au survol (jamais au clavier). Lues directement depuis les champs déjà
/// chargés par la liste (`CabinetPatient`) — plus de fetch par ligne.
/// `balanceDueCents`/`noShowCount` sont enrichis par la liste paginée
/// depuis #5112, `hasActiveAlerts` depuis #5970, `missingMutuelleCard`
/// depuis #7786 ; `guardians` reste `null` tant que l'endpoint liste n'est
/// pas enrichi pour ce champ (ticket dépendant distinct) — la ligne
/// s'affiche alors simplement sans pastille correspondante (best-effort).
class PatientAlertBadge extends StatelessWidget {
  const PatientAlertBadge({super.key, required this.patient});

  final CabinetPatient patient;

  List<_AlertPastilleData> get _pastilles {
    final pastilles = <_AlertPastilleData>[];
    final balanceDue = patient.balanceDueCents ?? 0;
    if (balanceDue > 0) {
      pastilles.add(const _AlertPastilleData('Impayé', _AlertSeverity.danger));
    } else if (patient.hasActiveAlerts == true) {
      pastilles.add(
        const _AlertPastilleData('Alerte accueil', _AlertSeverity.danger),
      );
    }
    final noShowCount = patient.noShowCount ?? 0;
    if (noShowCount > 0) {
      pastilles.add(
        _AlertPastilleData(
          '$noShowCount rendez-vous manqué${noShowCount > 1 ? 's' : ''}',
          _AlertSeverity.warn,
        ),
      );
    }
    if ((patient.guardians ?? const []).isNotEmpty) {
      pastilles.add(
        const _AlertPastilleData('Mineur · tuteur', _AlertSeverity.info),
      );
    }
    // #7786 : la carte mutuelle est facultative et rarement déposée — sa
    // présence/absence est une étiquette neutre (comme la maquette
    // `Secretariat Fiches patients v2.html`), pas une alerte danger. Avant
    // #7786 elle saturait `has_active_alerts` sur la quasi-totalité des
    // patients.
    if (patient.missingMutuelleCard == false) {
      pastilles.add(
        const _AlertPastilleData('Mutuelle à jour', _AlertSeverity.neutral),
      );
    }
    return pastilles;
  }

  @override
  Widget build(BuildContext context) {
    final pastilles = _pastilles;
    if (pastilles.isEmpty) return const SizedBox.shrink();
    return Wrap(
      key: const Key('patient_alert_badge'),
      spacing: 4,
      runSpacing: 4,
      children: [
        for (final pastille in pastilles) _AlertPastille(data: pastille),
      ],
    );
  }
}

/// Étiquette design-v2 : `font-size:10.5px;font-weight:600;
/// border-radius:5px;padding:2px 7px` (verbatim maquette, note #2).
class _AlertPastille extends StatelessWidget {
  const _AlertPastille({required this.data});

  final _AlertPastilleData data;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final (Color bg, Color fg, Color border) = switch (data.severity) {
      _AlertSeverity.danger => (
          tokens.dangerBg,
          tokens.dangerFg,
          NubiaColors.dangerBorder
        ),
      _AlertSeverity.warn => (
          tokens.warningBg,
          tokens.warningFg,
          NubiaColors.warningBorder
        ),
      _AlertSeverity.info => (
          tokens.infoBg,
          tokens.infoFg,
          NubiaColors.infoBorder
        ),
      _AlertSeverity.neutral => (
          tokens.neutralBg,
          tokens.neutralFg,
          NubiaColors.n200
        ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: border),
      ),
      child: Text(
        data.label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}

/// Fiche patient (informations administratives) — volet latéral persistant
/// (design-v2, #5116) : bordure gauche `borderSubtle`, fermeture explicite
/// via [onClose], sans repli sur `showModalBottomSheet`.
///
/// design-v2 (#5115) : chargement unique. Ouvrir un patient déclenchait
/// jusqu'ici quatre fetch indépendants (`GetCabinetPatient`,
/// `ListPatientTags`, `ListPatientDocuments`, `ListPatientAlerts`), chacun
/// avec son propre état de chargement et un échec silencieux
/// (`SizedBox.shrink()`) — une fiche pouvait s'afficher sans solde ni
/// étiquettes sans que rien ne le signale. Les 4 appels partent désormais
/// en parallèle depuis un seul point de déclenchement (`_load`), avec un
/// état de chargement unique et un échec visible par section. Les alertes
/// restent best-effort (#4093/#4094) : leur échec seul n'empêche pas de
/// consulter le reste de la fiche, mais devient visible.
class _PatientSheet extends StatefulWidget {
  const _PatientSheet({
    super.key,
    required this.patient,
    required this.onClose,
  });

  final CabinetPatient patient;
  final VoidCallback onClose;

  @override
  State<_PatientSheet> createState() => _PatientSheetState();
}

class _PatientSheetState extends State<_PatientSheet> {
  bool _loading = true;
  CabinetPatient? _patientDetail;
  String? _balanceError;
  List<PatientTag>? _tags;
  String? _tagsError;
  List<PatientDocument>? _documents;
  String? _documentsError;
  List<PatientAlert>? _alerts;
  String? _alertsError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final detailFuture =
        GetIt.instance<GetCabinetPatientUseCase>()(widget.patient.id);
    final tagsFuture =
        GetIt.instance<ListPatientTagsUseCase>()(widget.patient.id);
    final documentsFuture =
        GetIt.instance<ListPatientDocumentsUseCase>()(widget.patient.id);
    final alertsFuture =
        GetIt.instance<ListPatientAlertsUseCase>()(widget.patient.id);

    // Synchronisation des 4 appels sans dépendre de leur type de retour
    // respectif (chaque future est ensuite ré-attendue individuellement
    // ci-dessous — déjà résolue, donc immédiate).
    await Future.wait<Object?>(<Future<Object?>>[
      detailFuture,
      tagsFuture,
      documentsFuture,
      alertsFuture,
    ]);
    if (!mounted) return;

    final detailResult = await detailFuture;
    final tagsResult = await tagsFuture;
    final documentsResult = await documentsFuture;
    final alertsResult = await alertsFuture;

    setState(() {
      detailResult.fold(
        (failure) => _balanceError = failure.message,
        (patient) => _patientDetail = patient,
      );
      tagsResult.fold(
        (failure) => _tagsError = failure.message,
        (tags) => _tags = tags,
      );
      documentsResult.fold(
        (failure) => _documentsError = failure.message,
        (documents) => _documents = documents,
      );
      // Best-effort (#4093/#4094) : un échec des alertes seules ne bloque
      // pas le reste de la fiche — voir _PatientSheetAlertIndicator.
      alertsResult.fold(
        (failure) => _alertsError = failure.message,
        (alerts) => _alerts = alerts,
      );
      _loading = false;
    });
  }

  /// Déclaration DMSM depuis la fiche patient (#7169/#7170) : ouvre le
  /// dialogue de saisie, appelle `POST
  /// /v1/patients/:id/custom-device-declarations`, puis recharge les
  /// documents pour faire apparaître le PDF généré (`category = 'dmsm'`).
  Future<void> _declareDmsm(BuildContext context, String patientId) async {
    final input = await showDialog<({String labName, String deviceDescription})>(
      context: context,
      builder: (_) => const _DeclareDmsmDialog(),
    );
    if (input == null || !mounted) return;

    final result = await GetIt.instance<DeclareCustomDeviceUseCase>()(
      patientId: patientId,
      labName: input.labName,
      deviceDescription: input.deviceDescription,
    );
    if (!mounted) return;

    result.fold(
      (failure) => ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(failure.message)),
      ),
      (declaration) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('DMSM déclaré : ${declaration.filename}')),
        );
        _load();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final patient = widget.patient;

    // Uniquement des champs administratifs (cloisonnement : zéro clinique).
    // Ces champs viennent de la liste (déjà en mémoire) — pas du fetch
    // consolidé ci-dessus, donc toujours disponibles immédiatement.
    final rows = <(IconData, String, String)>[
      if (patient.birthDate != null)
        (Icons.cake_outlined, 'Naissance', _formatDate(patient.birthDate!)),
      if (patient.phone != null && patient.phone!.isNotEmpty)
        (Icons.phone_outlined, 'Téléphone', patient.phone!),
      if (patient.email != null && patient.email!.isNotEmpty)
        (Icons.mail_outline, 'Email', patient.email!),
      if (patient.socialSecurityNumber != null &&
          patient.socialSecurityNumber!.isNotEmpty)
        (
          Icons.badge_outlined,
          'N° sécurité sociale',
          patient.socialSecurityNumber!
        ),
      if (patient.lastVisitAt != null)
        (Icons.history, 'Dernière visite', _formatDate(patient.lastVisitAt!)),
    ];

    return Container(
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: tokens.borderSubtle)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _PatientSheetAlertsBanner(alerts: _alerts, error: _alertsError),
            Row(
              children: [
                NubiaAvatar(
                  initials: NubiaInitials.of(patient.fullName),
                  radius: 24,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    patient.fullName,
                    style: textTheme.titleLarge?.copyWith(
                      color: cs.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('patient_sheet_close'),
                  tooltip: 'Fermer',
                  icon: const Icon(Icons.close),
                  onPressed: widget.onClose,
                ),
              ],
            ),
            const SizedBox(height: 12),
            // Barre d'actions du comptoir (maquette design-v2, .acts) —
            // reprend un RDV, encaisse, rappelle sans quitter la fiche.
            // Mêmes destinations que le rail (`pro_config.dart` : « Prendre
            // un RDV » → [AppRouter.appointments], « Encaissements » →
            // [AppRouter.cabinetPayouts]).
            Row(
              children: [
                // #8518 — tiers égaux (flex implicite 1/1/1) tronquaient le
                // libellé le plus long (« Nouveau RDV » + icône) en
                // « Nouveau … » malgré une largeur de volet suffisante pour
                // les trois boutons. On pondère la répartition selon la
                // longueur des libellés plutôt que de la diviser à l'égal.
                // #9060 — #8518 avait donné le même poids (flex: 2) à
                // « Encaisser » (9 car.) et « Appeler » (7 car.), qui ne
                // pèsent pas pareil : seul « Encaisser » débordait. Poids
                // proportionnels aux trois libellés (11 / 9 / 7 car.).
                Expanded(
                  flex: 9,
                  child: NubiaButton(
                    key: const Key('patient_sheet_new_appointment'),
                    label: 'Nouveau RDV',
                    icon: Icons.event_available,
                    size: NubiaButtonSize.sm,
                    onPressed: () => context.go(AppRouter.appointments),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 8,
                  child: NubiaButton(
                    key: const Key('patient_sheet_collect_payment'),
                    label: 'Encaisser',
                    icon: Icons.payments,
                    variant: NubiaButtonVariant.secondary,
                    size: NubiaButtonSize.sm,
                    onPressed: () => context.go(AppRouter.cabinetPayouts),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 7,
                  child: NubiaButton(
                    key: const Key('patient_sheet_call'),
                    label: 'Appeler',
                    icon: Icons.call,
                    variant: NubiaButtonVariant.secondary,
                    size: NubiaButtonSize.sm,
                    onPressed: (patient.phone == null || patient.phone!.isEmpty)
                        ? null
                        : () async {
                            final called =
                                await callPhoneNumber(patient.phone!);
                            if (!called && context.mounted) {
                              showCallFailureSnackbar(context, patient.phone!);
                            }
                          },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            NubiaCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < rows.length; i++) ...[
                    if (i > 0) const SizedBox(height: 12),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(rows[i].$1, size: 20, color: cs.onSurfaceVariant),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                rows[i].$2,
                                style: textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                rows[i].$3,
                                style: textTheme.bodyMedium?.copyWith(
                                  color: cs.onSurface,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (rows.isEmpty)
                    Text(
                      'Aucune information administrative disponible.',
                      style: textTheme.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            if (_loading)
              const _PatientSheetSectionsSkeleton()
            else ...[
              PatientBalanceSection(
                patient: _patientDetail,
                error: _balanceError,
              ),
              if (_patientDetail?.referredByCorrespondentName != null) ...[
                const SizedBox(height: 16),
                PatientReferralSection(patient: _patientDetail!),
              ],
              const SizedBox(height: 16),
              PatientTagsSection(
                patientId: patient.id,
                initialTags: _tags,
                initialError: _tagsError,
              ),
              const SizedBox(height: 16),
              PatientDocumentsSection(
                documents: _documents,
                error: _documentsError,
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const Key('patient_declare_dmsm_button'),
                  onPressed: () => _declareDmsm(context, patient.id),
                  icon: const Icon(Icons.medical_information_outlined),
                  label: const Text('Déclarer un DMSM'),
                ),
              ),
            ],
            const SizedBox(height: 16),
            const _PatientSheetConfidentialityNotice(),
          ],
        ),
      ),
    );
  }
}

/// Dialogue de saisie d'une déclaration DMSM (#7169/#7170) : laboratoire +
/// description du dispositif, renvoyés via `Navigator.pop` — l'appel réseau
/// reste dans `_PatientSheetState._declareDmsm`, ce dialogue ne fait que
/// collecter la saisie.
class _DeclareDmsmDialog extends StatefulWidget {
  const _DeclareDmsmDialog();

  @override
  State<_DeclareDmsmDialog> createState() => _DeclareDmsmDialogState();
}

class _DeclareDmsmDialogState extends State<_DeclareDmsmDialog> {
  final _labNameCtrl = TextEditingController();
  final _descriptionCtrl = TextEditingController();

  @override
  void dispose() {
    _labNameCtrl.dispose();
    _descriptionCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final canConfirm = _labNameCtrl.text.trim().isNotEmpty &&
        _descriptionCtrl.text.trim().isNotEmpty;
    return AlertDialog(
      title: const Text('Déclarer un dispositif médical sur mesure'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const Key('dmsm_lab_name_field'),
              controller: _labNameCtrl,
              decoration: const InputDecoration(labelText: 'Laboratoire *'),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('dmsm_device_description_field'),
              controller: _descriptionCtrl,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'Description du dispositif *',
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annuler'),
        ),
        FilledButton(
          key: const Key('dmsm_declare_confirm'),
          onPressed: canConfirm
              ? () => Navigator.of(context).pop((
                    labName: _labNameCtrl.text.trim(),
                    deviceDescription: _descriptionCtrl.text.trim(),
                  ))
              : null,
          child: const Text('Déclarer'),
        ),
      ],
    );
  }
}

/// Bloc d'alertes en tête de fiche (design-v2, #5114) : alimenté par le
/// chargement unique de [_PatientSheetState] via `ListPatientAlertsUseCase`
/// — distinct des pastilles de la colonne « Alertes & étiquettes » de la
/// liste (`PatientAlertBadge`, #5113), qui lisent leurs propres champs déjà
/// présents sur `CabinetPatient` sans appeler ce use case. Le détail de
/// chaque alerte s'affiche en clair (une puce par alerte) au lieu d'un
/// tooltip sur une icône (note #2 de la maquette). Best-effort
/// (#4093/#4094) : un échec n'empêche pas de consulter le reste de la
/// fiche, mais devient visible au lieu d'un `SizedBox.shrink()` silencieux.
/// Cloisonnement : `PatientAlert.message` ne contient que du texte
/// administratif, zéro donnée clinique.
class _PatientSheetAlertsBanner extends StatelessWidget {
  const _PatientSheetAlertsBanner({required this.alerts, required this.error});

  final List<PatientAlert>? alerts;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;

    if (error != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Container(
          key: const Key('patient_sheet_alerts_error'),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: tokens.dangerBg,
            border: Border.all(color: NubiaColors.dangerBorder),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Icon(Icons.error, color: tokens.dangerFg, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Alertes accueil indisponibles.',
                  style: textTheme.bodyMedium?.copyWith(color: tokens.dangerFg),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final list = alerts ?? const [];
    if (list.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Container(
        key: const Key('patient_sheet_alerts_banner'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: tokens.dangerBg,
          border: Border.all(color: NubiaColors.dangerBorder),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.error, color: tokens.dangerFg, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${list.length} alerte${list.length > 1 ? 's' : ''}'
                    ' accueil',
                    style: textTheme.titleSmall?.copyWith(
                      color: tokens.dangerFg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final alert in list)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '• ',
                      style: textTheme.bodyMedium
                          ?.copyWith(color: tokens.dangerFg),
                    ),
                    Expanded(
                      child: Text(
                        alert.message,
                        style: textTheme.bodyMedium
                            ?.copyWith(color: tokens.dangerFg),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Skeleton du chargement unique de la fiche (design-v2, #5115) : un seul
/// bloc pour les 3 sections dépendantes du fetch consolidé (solde,
/// étiquettes, documents) — remplace les 3 skeletons indépendants qui
/// apparaissaient et disparaissaient chacun à son rythme.
class _PatientSheetSectionsSkeleton extends StatelessWidget {
  const _PatientSheetSectionsSkeleton();

  @override
  Widget build(BuildContext context) {
    return const Column(
      key: Key('patient_sheet_sections_loading'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NubiaSkeletonLoader(height: 20, borderRadius: 4),
        SizedBox(height: 16),
        NubiaSkeletonLoader(height: 32, borderRadius: 16),
        SizedBox(height: 16),
        NubiaSkeletonLoader(height: 48, borderRadius: 8),
      ],
    );
  }
}

/// Bandeau de cloisonnement en bas de fiche (design-v2, note #9) : la
/// mention passait jusqu'ici par les seuls commentaires de code (lignes
/// 16-19, 174-175, 272) — elle passe désormais à l'écran, avec le cas
/// ambigu des étiquettes (#4041) explicité : une étiquette comme « AVK »
/// est une consigne d'accueil saisie par le cabinet, pas un élément du
/// dossier médical.
class _PatientSheetConfidentialityNotice extends StatelessWidget {
  const _PatientSheetConfidentialityNotice();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('patient_sheet_confidentiality_notice'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield, size: 18, color: NubiaColors.n500),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Cloisonnement secrétariat : aucune donnée clinique. Les '
              "étiquettes sont administratives — « AVK » est ici une "
              "consigne d'accueil saisie par le cabinet, pas un élément "
              'du dossier médical.',
              style: TextStyle(fontSize: 11.5, color: NubiaColors.n600),
            ),
          ),
        ],
      ),
    );
  }
}

/// Solde restant dû du patient (US-4.6.2, #4044/#4045) — présentation pure :
/// [patient] et [error] proviennent du chargement unique de la fiche
/// (`_PatientSheetState._load`, design-v2 #5115), la liste (`PatientsLoaded`)
/// n'exposant pas `balanceDueCents` (seul le détail
/// `GET /cabinet/patients/:id` le renvoie). Best-effort : une fiche patient
/// reste consultable même si le solde ne charge pas, mais l'échec est
/// désormais visible — fini le `SizedBox.shrink()` silencieux.
class PatientBalanceSection extends StatelessWidget {
  const PatientBalanceSection({
    super.key,
    required this.patient,
    required this.error,
  });

  /// Détail patient déjà chargé par la fiche, `null` si [error] est défini.
  final CabinetPatient? patient;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    if (error != null) {
      return Row(
        children: [
          Icon(Icons.error_outline, size: 18, color: cs.error),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Solde indisponible : $error',
              key: const Key('patient_balance_error'),
              style: TextStyle(color: cs.error),
            ),
          ),
        ],
      );
    }
    final cents = patient?.balanceDueCents ?? 0;
    final noShowCount = patient?.noShowCount;
    final guardians = patient?.guardians ?? const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.account_balance_wallet_outlined,
                size: 18, color: cs.onSurfaceVariant),
            const SizedBox(width: 10),
            Text(
              'Solde : ${NubiaMoney.formatCents(cents)}',
              key: const Key('patient_balance'),
              style: cents > 0
                  ? TextStyle(color: cs.error, fontWeight: FontWeight.w600)
                  : null,
            ),
          ],
        ),
        if (noShowCount != null) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.person_off_outlined,
                  size: 18, color: cs.onSurfaceVariant),
              const SizedBox(width: 10),
              Text(
                'Rendez-vous manqués : $noShowCount',
                key: const Key('patient_no_show_count'),
                style: noShowCount > 0
                    ? TextStyle(color: cs.error, fontWeight: FontWeight.w600)
                    : null,
              ),
            ],
          ),
        ],
        if (guardians.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.shield_outlined, size: 18, color: cs.onSurfaceVariant),
              const SizedBox(width: 10),
              Text(
                'Tuteur : ${guardians.map((g) => g.fullName).join(', ')}',
                key: const Key('patient_guardians'),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Correspondant de l'annuaire du cabinet ayant adressé ce patient (#7193) —
/// présentation pure, lecture seule (aucun endpoint de modification côté
/// fiche existante ; le champ ne se renseigne qu'à la création rapide,
/// `patient_quick_create_page.dart`). [patient] vient du chargement unique
/// de la fiche (`_PatientSheetState._load`) — la liste (`PatientsLoaded`)
/// n'expose pas `referredByCorrespondentName`.
class PatientReferralSection extends StatelessWidget {
  const PatientReferralSection({super.key, required this.patient});

  final CabinetPatient patient;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Icon(Icons.person_search_outlined, size: 18, color: cs.onSurfaceVariant),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            'Adressé par : ${patient.referredByCorrespondentName}',
            key: const Key('patient_referred_by_correspondent'),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// Étiquettes administratives du patient (#4041) — chargement, ajout,
/// suppression. Distinct du journal clinique : zéro donnée de santé.
///
/// design-v2 (#5115) : [initialTags]/[initialError] viennent du chargement
/// unique de la fiche (`_PatientSheetState._load`) — plus de fetch au
/// montage. Un rechargement ([_reload]) reste local à cette section : il
/// n'a lieu qu'après une mutation (ajout/suppression), pas à l'ouverture.
class PatientTagsSection extends StatefulWidget {
  const PatientTagsSection({
    super.key,
    required this.patientId,
    required this.initialTags,
    required this.initialError,
  });

  final String patientId;
  final List<PatientTag>? initialTags;
  final String? initialError;

  @override
  State<PatientTagsSection> createState() => _PatientTagsSectionState();
}

class _PatientTagsSectionState extends State<PatientTagsSection> {
  List<PatientTag>? _tags;
  String? _error;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _tags = widget.initialTags;
    _error = widget.initialError;
  }

  /// Recharge après une mutation (ajout/suppression) — le chargement
  /// initial, lui, est fait une seule fois par `_PatientSheetState` (#5115).
  Future<void> _reload() async {
    final result =
        await GetIt.instance<ListPatientTagsUseCase>()(widget.patientId);
    if (!mounted) return;
    result.fold(
      (failure) => setState(() => _error = failure.message),
      (tags) => setState(() {
        _tags = tags;
        _error = null;
      }),
    );
  }

  Future<void> _addTag(String label) async {
    setState(() => _submitting = true);
    final result = await GetIt.instance<CreatePatientTagUseCase>()(
      widget.patientId,
      label: label,
    );
    if (!mounted) return;
    setState(() => _submitting = false);
    result.fold(
      (failure) => ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(failure.message))),
      (_) => _reload(),
    );
  }

  Future<void> _removeTag(String tagId) async {
    final result = await GetIt.instance<DeletePatientTagUseCase>()(
      widget.patientId,
      tagId,
    );
    if (!mounted) return;
    result.fold(
      (failure) => ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(failure.message))),
      (_) => _reload(),
    );
  }

  Future<void> _openAddDialog() async {
    final controller = TextEditingController();
    final label = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nouvelle étiquette'),
        content: NubiaTextField(
          key: const Key('patient_tag_label_field'),
          controller: controller,
          label: 'Libellé',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Annuler'),
          ),
          TextButton(
            key: const Key('patient_tag_dialog_confirm'),
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('Ajouter'),
          ),
        ],
      ),
    );
    if (label != null && label.isNotEmpty) {
      await _addTag(label);
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final tags = _tags;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('Étiquettes', style: textTheme.titleSmall),
            const Spacer(),
            IconButton(
              key: const Key('patient_tags_add_button'),
              icon: _submitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add),
              tooltip: 'Ajouter une étiquette',
              onPressed: _submitting ? null : _openAddDialog,
            ),
          ],
        ),
        if (_error != null)
          Text(_error!, style: TextStyle(color: cs.error))
        else if (tags == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: NubiaSkeletonLoader(height: 32, borderRadius: 16),
          )
        else if (tags.isEmpty)
          Text(
            'Aucune étiquette.',
            key: const Key('patient_tags_empty'),
            style: textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          )
        else
          Wrap(
            key: const Key('patient_tags_wrap'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tag in tags)
                NubiaChip(
                  key: Key('patient_tag_${tag.id}'),
                  label: tag.label,
                  variant: NubiaChipVariant.input,
                  onRemove: () => _removeTag(tag.id),
                ),
            ],
          ),
      ],
    );
  }
}

/// Documents du dossier patient (GED, §4.4, #4042) — liste vide/remplie.
/// Upload hors scope ici : `POST .../documents` déjà exposé côté API,
/// reste à câbler dans un futur écran dédié si besoin.
///
/// design-v2 (#5115) : présentation pure — [documents]/[error] viennent du
/// chargement unique de la fiche (`_PatientSheetState._load`), plus de
/// fetch dédié ni de skeleton local.
class PatientDocumentsSection extends StatelessWidget {
  const PatientDocumentsSection({
    super.key,
    required this.documents,
    required this.error,
  });

  final List<PatientDocument>? documents;
  final String? error;

  IconData _iconFor(String mimeType) {
    if (mimeType.startsWith('image/')) return Icons.image_outlined;
    if (mimeType == 'application/pdf') return Icons.picture_as_pdf_outlined;
    return Icons.insert_drive_file_outlined;
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes o';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(0)} Ko';
    return '${(kb / 1024).toStringAsFixed(1)} Mo';
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final docs = documents;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Documents', style: textTheme.titleSmall),
        const SizedBox(height: 8),
        if (error != null)
          Text(
            'Documents indisponibles : $error',
            key: const Key('patient_documents_error'),
            style: TextStyle(color: cs.error),
          )
        else if (docs == null || docs.isEmpty)
          Text(
            'Aucun document.',
            key: const Key('patient_documents_empty'),
            style: textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          )
        else
          Column(
            key: const Key('patient_documents_list'),
            children: [
              for (final doc in docs)
                ListRow(
                  key: Key('patient_document_${doc.id}'),
                  leading: Icon(_iconFor(doc.mimeType), color: cs.primary),
                  title: doc.filename,
                  subtitle: '${doc.category} · ${_formatSize(doc.sizeBytes)}',
                ),
            ],
          ),
      ],
    );
  }
}

/// Skeleton de chargement de la liste patients (barre de recherche + lignes).
class _PatientsSkeleton extends StatelessWidget {
  const _PatientsSkeleton();

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('patients_loading'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        const NubiaSkeletonLoader(height: 48, borderRadius: 8),
        const SizedBox(height: 16),
        for (var i = 0; i < 8; i++) ...[
          const NubiaSkeletonLoader(height: 56, borderRadius: 12),
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}
