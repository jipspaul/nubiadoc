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
import 'agenda_bloc.dart';
import 'agenda_event.dart';
import 'agenda_state.dart';

DateTime _currentWeekStart() {
  final now = DateTime.now();
  return now.subtract(Duration(days: now.weekday - 1));
}

/// Créneaux réellement réservables pour le picker « Nouveau RDV » (#3466).
///
/// `slot.isAvailable` (statut `open`) ne suffit pas : les données peuvent
/// contenir un créneau ouvert qui chevauche un RDV déjà posé pour le même
/// praticien. Le réserver déclenche la contrainte d'exclusion back
/// (`appointment_no_overlap`) → 409 `slot_taken`. On exclut donc tout créneau
/// ouvert chevauchant un RDV non annulé du même praticien (les RDV connus étant
/// ceux de la semaine chargée dans l'agenda).
List<Slot> bookableSlots(List<Slot> slots, List<AgendaEntry> entries) {
  final booked = entries
      .where((e) => !e.isFree && e.status != 'cancelled')
      .toList(growable: false);
  bool overlapsBooked(Slot s) {
    for (final e in booked) {
      if (e.practitionerId == s.practitionerId &&
          s.startsAt.isBefore(e.endsAt) &&
          e.startsAt.isBefore(s.endsAt)) {
        return true;
      }
    }
    return false;
  }

  return slots
      .where((s) => s.isAvailable && !overlapsBooked(s))
      .toList(growable: false);
}

// ---------------------------------------------------------------------------

String _dayKey(DateTime d) => '${d.year}-${d.month}-${d.day}';

/// Contenu de la destination « agenda » du shell (`router/app_router.dart`).
///
/// #5083 — cadrage : la maquette `design/v2-screens/secretariat-agenda.png`
/// affiche un rail de navigation gauche (`space_dashboard`, `calendar_month`,
/// `groups`, `meeting_room`, `description`, `payments`, `inventory_2`,
/// `settings`) à titre de décor de mise en situation (point 9, verbatim :
/// « la refonte du shell n'est pas dans cette itération »). Ce rail est déjà
/// fourni par `SecretariatShell`/`ProShell` (voir README.md « Navigation —
/// surface unique (#5154) ») ; [AgendaPage] ne doit PAS le redessiner ni le
/// dupliquer — elle reste uniquement le contenu de la branche « agenda ».
class AgendaPage extends StatelessWidget {
  const AgendaPage({super.key, this.openAppointmentId});

  /// RDV à sélectionner à l'ouverture (volet latéral déjà ouvert dessus,
  /// #5079) — passé en `extra` depuis le ticket « Appeler » du tableau de
  /// bord secrétariat (#6246), pour cibler directement le RDV du ticket
  /// plutôt que la grille hebdomadaire complète.
  final String? openAppointmentId;

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => GetIt.instance<AgendaBloc>()
        ..add(AgendaLoadRequested(weekStart: _currentWeekStart())),
      child: _AgendaBody(openAppointmentId: openAppointmentId),
    );
  }
}

// ---------------------------------------------------------------------------

class _AgendaBody extends StatefulWidget {
  const _AgendaBody({this.openAppointmentId});

  final String? openAppointmentId;

  @override
  State<_AgendaBody> createState() => _AgendaBodyState();
}

class _AgendaBodyState extends State<_AgendaBody> {
  Completer<void>? _refreshCompleter;

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<AgendaBloc, AgendaState>(
      listener: (context, state) {
        if (state is AgendaLoaded || state is AgendaError) {
          _refreshCompleter?.complete();
          _refreshCompleter = null;
        }
        if (state is AgendaLoaded && state.actionError != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.actionError!)),
          );
        }
      },
      builder: (context, state) {
        if (state is AgendaInitial || state is AgendaLoading) {
          return const _AgendaSkeleton();
        }
        if (state is AgendaError) {
          return NubiaErrorWidget(
            key: const Key('agenda_error'),
            message: state.message,
            onRetry: () => context.read<AgendaBloc>().add(
                  AgendaLoadRequested(weekStart: _currentWeekStart()),
                ),
          );
        }
        if (state is AgendaLoaded) {
          return _LoadedView(
            state: state,
            onRefresh: () {
              _refreshCompleter = Completer<void>();
              context.read<AgendaBloc>().add(
                    AgendaLoadRequested(weekStart: state.weekStart),
                  );
              return _refreshCompleter!.future;
            },
            initialSelectedEntryId: widget.openAppointmentId,
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

// ---------------------------------------------------------------------------

class _LoadedView extends StatefulWidget {
  const _LoadedView({
    required this.state,
    required this.onRefresh,
    this.initialSelectedEntryId,
  });
  final AgendaLoaded state;
  final Future<void> Function() onRefresh;
  final String? initialSelectedEntryId;

  @override
  State<_LoadedView> createState() => _LoadedViewState();
}

class _LoadedViewState extends State<_LoadedView> {
  /// Praticiens actuellement filtrés (puces à bascule, maquette design-v2,
  /// #5076) — vide = tous les praticiens affichés ; plusieurs praticiens
  /// peuvent être actifs simultanément (pas un filtre exclusif comme
  /// l'ancien `DropdownButton`).
  final Set<String> _practitionerFilter = <String>{};
  String _searchQuery = '';
  String? _selectedEntryId;

  final FocusNode _listFocusNode = FocusNode(debugLabel: 'agenda_list');
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'agenda_search');

  @override
  void initState() {
    super.initState();
    _selectedEntryId = widget.initialSelectedEntryId;
    // `autofocus` seul ne suffit pas ici : la route hôte (ModalRoute) prend
    // le focus initial en premier — demande explicite pour que
    // ←/→/↑/↓/⏎/T fonctionnent dès l'affichage de la grille, sans clic
    // préalable (même pattern que stock_page.dart, #5188).
    _listFocusNode.requestFocus();
  }

  @override
  void dispose() {
    _listFocusNode.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Map<String, String> get _practitioners {
    // #4666 : roster complet (via state.practitionerNames, résolu depuis
    // ListCabinetPractitionersUseCase) — ne pas reconstruire depuis
    // `entries` seules : un praticien sans créneau/RDV cette semaine
    // disparaissait alors du filtre et du picker « Nouveau RDV ».
    final practitioners = <String, String>{...widget.state.practitionerNames};
    for (final e in widget.state.entries) {
      if (e.practitionerName.isNotEmpty) {
        practitioners.putIfAbsent(e.practitionerId, () => e.practitionerName);
      }
    }
    return practitioners;
  }

  List<AgendaEntry> get _filteredEntries {
    final query = _searchQuery.trim().toLowerCase();
    return widget.state.entries.where((e) {
      if (_practitionerFilter.isNotEmpty &&
          !_practitionerFilter.contains(e.practitionerId)) {
        return false;
      }
      if (query.isEmpty) return true;
      return (e.patientName ?? '').toLowerCase().contains(query);
    }).toList();
  }

  void _togglePractitionerFilter(String practitionerId) {
    setState(() {
      if (!_practitionerFilter.remove(practitionerId)) {
        _practitionerFilter.add(practitionerId);
      }
    });
  }

  /// Créneaux libres affichés dans la grille (#5069/#5077) — mêmes créneaux
  /// bookables que le picker « Nouveau RDV » (#3466, [bookableSlots]), pour
  /// que la pastille cliquée dans la grille ouvre le dialogue avec un
  /// créneau qui ne déclenchera pas un 409 `slot_taken`. Filtrés par le
  /// même filtre praticien que la grille (pas par la recherche patient, qui
  /// ne s'applique pas à un créneau libre).
  List<Slot> get _filteredFreeSlots {
    final slots =
        bookableSlots(widget.state.availableSlots, widget.state.entries);
    if (_practitionerFilter.isEmpty) return slots;
    return slots
        .where((s) => _practitionerFilter.contains(s.practitionerId))
        .toList(growable: false);
  }

  void _selectEntry(String entryId) {
    setState(() => _selectedEntryId = entryId);
  }

  /// RDV pointé par [_selectedEntryId] (volet latéral, #5079) — cherche dans
  /// `widget.state.entries` plutôt que `_filteredEntries` : un changement de
  /// filtre praticien/recherche ne doit pas fermer le volet d'un RDV déjà
  /// sélectionné qui sort du filtre.
  AgendaEntry? get _selectedEntry {
    final id = _selectedEntryId;
    if (id == null) return null;
    for (final e in widget.state.entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  void _loadWeek(DateTime weekStart) {
    context.read<AgendaBloc>().add(AgendaLoadRequested(weekStart: weekStart));
  }

  void _selectDelta(int delta, List<AgendaEntry> entries) {
    if (entries.isEmpty) return;
    final currentIndex = _selectedEntryId == null
        ? -1
        : entries.indexWhere((e) => e.id == _selectedEntryId);
    final next = (currentIndex + delta).clamp(0, entries.length - 1);
    setState(() => _selectedEntryId = entries[next].id);
  }

  void _confirmSelected(List<AgendaEntry> entries) {
    final index = _selectedEntryId == null
        ? -1
        : entries.indexWhere((e) => e.id == _selectedEntryId);
    if (index == -1) return;
    final selected = entries[index];
    // Même règle que le bouton Confirmer du volet (_AgendaDetailPanel) :
    // un RDV libre ou déjà confirmé n'a pas d'action ici (409 sinon).
    if (selected.isFree || selected.isConfirmed) return;
    context.read<AgendaBloc>().add(
          AgendaAppointmentConfirmRequested(appointmentId: selected.id),
        );
  }

  /// Raccourcis clavier agenda (maquette design-v2, pied de grille, #5082) :
  /// ←/→ semaine préc./suiv., ↑/↓ sélection RDV, ⏎ confirme la sélection, T
  /// revient à aujourd'hui, / focus la recherche patient. ⌘N/Ctrl+N est câblé
  /// via [CallbackShortcuts] dans [build] (#6413) ; ⌘K (palette de commandes)
  /// n'est PAS
  /// câblé ici : `ProShell`/`SecretariatShell` l'ouvre déjà globalement
  /// (recherche globale, #5389) et enveloppe cette page, donc le raccourci
  /// fonctionne déjà sur cet écran sans code dédié.
  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final entries = _filteredEntries;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        _loadWeek(widget.state.weekStart.subtract(const Duration(days: 7)));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        _loadWeek(widget.state.weekStart.add(const Duration(days: 7)));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyT:
        _loadWeek(_currentWeekStart());
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _selectDelta(1, entries);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        _selectDelta(-1, entries);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        _confirmSelected(entries);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.slash:
        if (!_searchFocusNode.hasFocus) {
          _searchFocusNode.requestFocus();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    final practitioners = _practitioners;
    final filteredEntries = _filteredEntries;

    void newAppointmentShortcut() {
      if (!widget.state.actionInProgress) {
        _showNewAppointmentDialog(context, widget.state, practitioners);
      }
    }

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true):
            newAppointmentShortcut,
        const SingleActivator(LogicalKeyboardKey.keyN, control: true):
            newAppointmentShortcut,
      },
      child: Focus(
        focusNode: _listFocusNode,
        onKeyEvent: _handleKey,
        child: _buildBody(context, practitioners, filteredEntries),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    Map<String, String> practitioners,
    List<AgendaEntry> filteredEntries,
  ) {
    return Column(
      children: [
        if (widget.state.actionInProgress)
          const LinearProgressIndicator(key: Key('agenda_action_progress')),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Agenda du cabinet',
                      style:
                          Theme.of(context).textTheme.headlineSmall?.copyWith(
                                color: Theme.of(context).colorScheme.onSurface,
                              ),
                    ),
                    const SizedBox(height: 2),
                    _AgendaStats(
                      rdvCount: widget.state.entries
                          .where((e) => !e.isFree && !e.isCancelled)
                          .length,
                      pendingCount:
                          widget.state.entries.where((e) => e.isPending).length,
                      freeSlotsCount: bookableSlots(
                              widget.state.availableSlots, widget.state.entries)
                          .length,
                    ),
                  ],
                ),
              ),
              NubiaButton(
                key: const Key('new_appointment_button'),
                label: 'Nouveau RDV',
                icon: Icons.add,
                onPressed: widget.state.actionInProgress
                    ? null
                    : () => _showNewAppointmentDialog(
                          context,
                          widget.state,
                          practitioners,
                        ),
              ),
              const Padding(
                padding: EdgeInsets.only(left: 8),
                child: NubiaBadge.label(label: '⌘N'),
              ),
            ],
          ),
        ),
        _WeekNavBar(
          weekStart: widget.state.weekStart,
          onPrevWeek: () => _loadWeek(
              widget.state.weekStart.subtract(const Duration(days: 7))),
          onNextWeek: () =>
              _loadWeek(widget.state.weekStart.add(const Duration(days: 7))),
          onToday: () => _loadWeek(_currentWeekStart()),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final chips = _PractitionerFilterChips(
                practitioners: practitioners,
                entries: widget.state.entries,
                selected: _practitionerFilter,
                onToggle: _togglePractitionerFilter,
              );
              final search = NubiaSearchBar(
                key: const Key('agenda_patient_search'),
                focusNode: _searchFocusNode,
                hint: 'Rechercher un patient',
                onChanged: (value) => setState(() => _searchQuery = value),
                locationChip:
                    _searchQuery.isEmpty ? const _SearchShortcutHint() : null,
              );
              // Repli en colonne sous ce seuil (#8774) : au-delà, la barre
              // de recherche (240px fixe) + sa gouttière (12px) ne laissent
              // plus assez de place à la bande de puces praticien pour
              // afficher une puce complète — elle se trouve comprimée sous
              // sa largeur de contenu, à l'encontre de l'intention du
              // SingleChildScrollView de _PractitionerFilterChips (#3896).
              if (constraints.maxWidth < 444) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    chips,
                    const SizedBox(height: 8),
                    search,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: chips),
                  const SizedBox(width: 12),
                  SizedBox(width: 240, child: search),
                ],
              );
            },
          ),
        ),
        const Divider(height: 1),
        Expanded(
          // Row (plutôt que le volet en Positioned plein-hauteur d'avant,
          // #7527) : le volet (296px fixe) rétrécit la grille au lieu de se
          // superposer à la page. Row scopé à cette seule zone (sous la
          // barre d'outils, la nav semaine et les filtres, qui restent hors
          // de ce Row) : la maquette design-v2 (note 1, grille 7 colonnes +
          // note 5, volet à côté) tient sans réintroduire l'overflow mobile
          // du test #3896, puisque seule la grille se compresse — jamais la
          // barre d'outils.
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: filteredEntries.isEmpty
                    ? const NubiaEmptyState(
                        key: Key('agenda_empty'),
                        icon: Icons.calendar_month_outlined,
                        title: 'Aucun rendez-vous cette semaine',
                      )
                    : RefreshIndicator(
                        key: const Key('agenda_refresh_indicator'),
                        onRefresh: widget.onRefresh,
                        child: SingleChildScrollView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.symmetric(
                              vertical: 8, horizontal: 16),
                          child: _AgendaWeekGrid(
                            weekStart: widget.state.weekStart,
                            entries: filteredEntries,
                            freeSlots: _filteredFreeSlots,
                            practitionerNames: practitioners,
                            selectedEntryId: _selectedEntryId,
                            onEntryTap: _selectEntry,
                            onSlotTap: (slot) => _showNewAppointmentDialog(
                              context,
                              widget.state,
                              practitioners,
                              initialSlot: slot,
                            ),
                          ),
                        ),
                      ),
              ),
              // Volet latéral détail du RDV sélectionné (maquette design-v2,
              // #5079) : seulement pour un RDV réel (pas un créneau libre,
              // qui n'a ni identité ni statut à détailler).
              if (_selectedEntry != null && !_selectedEntry!.isFree)
                _AgendaDetailPanel(
                  entry: _selectedEntry!,
                  practitionerNames: practitioners,
                  actionInProgress: widget.state.actionInProgress,
                  onClose: () => setState(() => _selectedEntryId = null),
                  onConfirm: () => context.read<AgendaBloc>().add(
                        AgendaAppointmentConfirmRequested(
                            appointmentId: _selectedEntry!.id),
                      ),
                  onCheckin: () => context.read<AgendaBloc>().add(
                        AgendaAppointmentCheckinRequested(
                            appointmentId: _selectedEntry!.id),
                      ),
                  onCancel: () => context.read<AgendaBloc>().add(
                        AgendaAppointmentCancelRequested(
                            appointmentId: _selectedEntry!.id),
                      ),
                  onReschedule: (newStartsAt) => context.read<AgendaBloc>().add(
                        AgendaAppointmentRescheduleRequested(
                          appointmentId: _selectedEntry!.id,
                          newStartsAt: newStartsAt,
                        ),
                      ),
                ),
            ],
          ),
        ),
        const _AgendaConfidentialityNotice(),
        if (practitioners.isNotEmpty || _filteredFreeSlots.isNotEmpty)
          _AgendaFootLegend(
            practitioners: practitioners,
            showFreeSlotHint: _filteredFreeSlots.isNotEmpty,
          ),
      ],
    );
  }

  void _showNewAppointmentDialog(
    BuildContext context,
    AgendaLoaded state,
    Map<String, String> practitioners, {
    Slot? initialSlot,
  }) {
    final availableSlots = bookableSlots(state.availableSlots, state.entries);
    showDialog<void>(
      context: context,
      builder: (_) => _NewAppointmentDialog(
        availableSlots: availableSlots,
        initialSlot: initialSlot,
        practitioners: practitioners,
        onConfirm: (appointment, {taskTitle, taskAssigneeUserId}) =>
            context.read<AgendaBloc>().add(
                  AgendaAppointmentCreateRequested(
                    appointment: appointment,
                    assistantTaskTitle: taskTitle,
                    assistantTaskAssigneeUserId: taskAssigneeUserId,
                  ),
                ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Mention de cloisonnement secrétariat (maquette design-v2, note #8, #5080) :
/// passait jusqu'ici par le seul commentaire de code sur `_EntryCard`
/// (aucune donnée clinique — motif administratif, praticien, uniquement).
/// La mention passe désormais à l'écran plutôt que dans le source.
class _AgendaConfidentialityNotice extends StatelessWidget {
  const _AgendaConfidentialityNotice();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('agenda_confidentiality_notice'),
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield, size: 18, color: NubiaColors.n400),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Aucune donnée clinique côté secrétariat — motif administratif '
              'uniquement, cloisonnement conservé.',
              style: TextStyle(fontSize: 11.5, color: NubiaColors.n600),
            ),
          ),
        ],
      ),
    );
  }
}

/// Trois compteurs nommés de la barre d'outils (maquette design-v2, #5081) :
/// RDV, à confirmer (teinté `warning` — c'est la file de travail du
/// secrétariat) et créneaux libres. Remplace l'ancien libellé ambigu
/// « N créneau(x) cette semaine » (mélangeait RDV et créneaux libres) et le
/// second compteur de disponibilités affiché plus bas dans la page.
class _AgendaStats extends StatelessWidget {
  const _AgendaStats({
    required this.rdvCount,
    required this.pendingCount,
    required this.freeSlotsCount,
  });

  final int rdvCount;
  final int pendingCount;
  final int freeSlotsCount;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final neutralStyle =
        textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant);

    // Wrap (plutôt qu'un Row de Flexible) : sous ~390px les trois libellés
    // n'ont plus la place de s'afficher côte à côte sans être rognés par
    // l'ellipsis (#8799). Le Wrap les passe à la ligne au besoin, ce qui
    // garde chaque compteur complet — c'est tout l'objet de #5081.
    return Wrap(
      spacing: 12,
      runSpacing: 4,
      children: [
        Text(
          '$rdvCount RDV',
          key: const Key('agenda_stats_rdv'),
          style: neutralStyle,
        ),
        Text(
          '$pendingCount à confirmer',
          key: const Key('agenda_stats_pending'),
          style: neutralStyle?.copyWith(
            color: tokens.warningFg,
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(
          '$freeSlotsCount ${pluralize(freeSlotsCount, "créneau", "créneaux")} '
          '${pluralize(freeSlotsCount, "libre")}',
          key: const Key('agenda_stats_free'),
          style: neutralStyle,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Rangée de puces à bascule du filtre praticien (maquette design-v2,
/// `secretariat-agenda.png`, #5076) — remplace le `DropdownButton` (coûtait
/// deux clics et cachait le roster). Roster complet via `practitioners`
/// (#4666 : un praticien sans RDV cette semaine reste affiché, « · 0 »).
/// Plusieurs puces peuvent être actives simultanément (filtre non exclusif,
/// cf. maquette).
class _PractitionerFilterChips extends StatelessWidget {
  const _PractitionerFilterChips({
    required this.practitioners,
    required this.entries,
    required this.selected,
    required this.onToggle,
  });

  final Map<String, String> practitioners;
  final List<AgendaEntry> entries;
  final Set<String> selected;
  final void Function(String practitionerId) onToggle;

  int _countFor(String practitionerId) => entries
      .where((e) =>
          !e.isFree && !e.isCancelled && e.practitionerId == practitionerId)
      .length;

  @override
  Widget build(BuildContext context) {
    // Défilement horizontal (plutôt qu'un Wrap) : un roster nombreux sur un
    // viewport étroit (mobile, cf. test #3896) ne doit pas comprimer une
    // puce sous sa largeur de contenu — l'ancien Row de compteurs a déjà
    // débordé pour cette raison.
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final p in practitioners.entries) ...[
            NubiaChip(
              key: Key('practitioner_chip_${p.key}'),
              label: p.value,
              dotColor: _practitionerBlockStyle(p.key, practitioners).border,
              count: _countFor(p.key),
              selected: selected.contains(p.key),
              onTap: () => onToggle(p.key),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Barre de navigation semaine (maquette design-v2, pied de grille, #5082) :
/// ←/→ (boutons ou raccourcis clavier) changent de semaine, bouton
/// « Aujourd'hui »/raccourci T revient à la semaine courante.
class _WeekNavBar extends StatelessWidget {
  const _WeekNavBar({
    required this.weekStart,
    required this.onPrevWeek,
    required this.onNextWeek,
    required this.onToday,
  });

  final DateTime weekStart;
  final VoidCallback onPrevWeek;
  final VoidCallback onNextWeek;
  final VoidCallback onToday;

  static const _months = [
    'jan.',
    'fév.',
    'mar.',
    'avr.',
    'mai',
    'juin',
    'juil.',
    'août',
    'sep.',
    'oct.',
    'nov.',
    'déc.',
  ];

  String get _label {
    final weekEnd = weekStart.add(const Duration(days: 6));
    final startMonth = _months[weekStart.month - 1];
    final endMonth = _months[weekEnd.month - 1];
    if (weekStart.month == weekEnd.month) {
      return 'Semaine du ${weekStart.day} au ${weekEnd.day} $startMonth '
          '${weekStart.year}';
    }
    return 'Semaine du ${weekStart.day} $startMonth au ${weekEnd.day} '
        '$endMonth ${weekEnd.year}';
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        children: [
          IconButton(
            key: const Key('agenda_prev_week'),
            icon: const Icon(Icons.chevron_left),
            tooltip: 'Semaine précédente',
            onPressed: onPrevWeek,
          ),
          Expanded(
            child: Text(
              _label,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          IconButton(
            key: const Key('agenda_next_week'),
            icon: const Icon(Icons.chevron_right),
            tooltip: 'Semaine suivante',
            onPressed: onNextWeek,
          ),
          const SizedBox(width: 8),
          NubiaButton(
            key: const Key('agenda_today_button'),
            label: "Aujourd'hui",
            size: NubiaButtonSize.sm,
            variant: NubiaButtonVariant.tertiary,
            onPressed: onToday,
          ),
          const SizedBox(width: 6),
          const NubiaBadge.label(label: 'T'),
          const SizedBox(width: 6),
          IconButton(
            key: const Key('agenda_open_brief'),
            icon: const Icon(Icons.summarize_outlined),
            tooltip: 'Brief',
            onPressed: () => context.push(AppRouter.cabinetBrief),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Indice du raccourci clavier « / » — affiché à droite de la recherche
/// patient tant qu'elle est vide (maquette design-v2, pied de grille).
class _SearchShortcutHint extends StatelessWidget {
  const _SearchShortcutHint();

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: tokens.borderSubtle,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: tokens.borderDefault),
      ),
      child: Text(
        '/',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: tokens.textTertiary,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _NewAppointmentDialog extends StatefulWidget {
  const _NewAppointmentDialog({
    required this.availableSlots,
    required this.practitioners,
    required this.onConfirm,
    this.initialSlot,
  });

  final List<Slot> availableSlots;
  final Map<String, String> practitioners;

  /// [taskTitle]/[taskAssigneeUserId] portent la « tâche pour l'assistante »
  /// optionnelle (#7210) posée depuis ce formulaire.
  final void Function(
    CabinetAppointment appointment, {
    String? taskTitle,
    String? taskAssigneeUserId,
  }) onConfirm;

  /// Créneau pré-sélectionné (#5077 : clic sur une pastille de créneau
  /// libre de la grille) — le dialogue s'ouvre alors directement sur le
  /// créneau visé, sans repasser par le picker déroulant.
  final Slot? initialSlot;

  @override
  State<_NewAppointmentDialog> createState() => _NewAppointmentDialogState();
}

class _NewAppointmentDialogState extends State<_NewAppointmentDialog> {
  Slot? _selectedSlot;
  CabinetPatient? _selectedPatient;
  final _motifCtrl = TextEditingController();
  final _patientSearchCtrl = TextEditingController();
  String _patientQuery = '';

  // Le back attend un `patient_id` (UUID d'une fiche patient du cabinet), pas
  // un nom libre. La recherche interroge le serveur (`q`, #7350) plutôt que
  // de filtrer une page locale : la patientèle dépasse la taille d'une page
  // (#5078 : champ de recherche, plus un dropdown de toute la patientèle).
  List<CabinetPatient> _searchResults = const [];
  bool _searchingPatients = false;
  String? _patientsError;
  Timer? _patientSearchDebounce;

  // #7210 : « tâche pour l'assistante » optionnelle posée depuis ce
  // formulaire — repliée par défaut, ne charge le roster du cabinet que si
  // la case est cochée.
  bool _addAssistantTask = false;
  final _taskTitleCtrl = TextEditingController();
  Member? _taskAssignee;
  List<Member> _members = const [];
  bool _loadingMembers = false;

  @override
  void initState() {
    super.initState();
    _selectedSlot = widget.initialSlot;
  }

  /// Recherche patient serveur (#7350, débouncée 300ms comme la recherche
  /// globale, cf. `global_search_dialog.dart`) — la saisie précédente ne
  /// déclenchait aucune requête et filtrait localement les 50 fiches d'une
  /// seule page, rendant introuvable tout patient hors de cette page.
  void _onPatientQueryChanged(String value) {
    setState(() => _patientQuery = value);
    _patientSearchDebounce?.cancel();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _searchResults = const [];
        _searchingPatients = false;
        _patientsError = null;
      });
      return;
    }
    _patientSearchDebounce = Timer(
        const Duration(milliseconds: 300), () => _searchPatients(trimmed));
  }

  Future<void> _searchPatients(String query) async {
    setState(() {
      _searchingPatients = true;
      _patientsError = null;
    });
    final result = await GetIt.instance<ListCabinetPatientsUseCase>()(q: query);
    if (!mounted) return;
    result.fold(
      (failure) => setState(() {
        _searchingPatients = false;
        _patientsError = failure.message;
      }),
      (patients) => setState(() {
        _searchingPatients = false;
        _searchResults = patients;
      }),
    );
  }

  Future<void> _loadMembers() async {
    setState(() => _loadingMembers = true);
    final result = await GetIt.instance<ListMembersUseCase>()();
    if (!mounted) return;
    result.fold(
      (_) => setState(() => _loadingMembers = false),
      (members) => setState(() {
        _members = members;
        _loadingMembers = false;
      }),
    );
  }

  @override
  void dispose() {
    _patientSearchDebounce?.cancel();
    _motifCtrl.dispose();
    _patientSearchCtrl.dispose();
    _taskTitleCtrl.dispose();
    super.dispose();
  }

  String _slotLabel(Slot slot) {
    const weekdays = ['Lun', 'Mar', 'Mer', 'Jeu', 'Ven', 'Sam', 'Dim'];
    const months = [
      'jan.',
      'fév.',
      'mar.',
      'avr.',
      'mai',
      'juin',
      'juil.',
      'août',
      'sep.',
      'oct.',
      'nov.',
      'déc.',
    ];
    // Conversion via `.toLocal()` avant de lire heure/minute — évite le
    // piège UTC #3856 (les `DateTime` remontés par l'API sont en UTC).
    final d = slot.startsAt.toLocal();
    final h =
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    return '${weekdays[d.weekday - 1]} ${d.day} ${months[d.month - 1]} – $h';
  }

  /// Champ patient (#5078) : recherche par nom interrogeant le serveur
  /// (`q`, débouncée — #7350), plutôt qu'un `DropdownButton` listant toute la
  /// patientèle ou qu'un filtre local sur une seule page. Le back attend un
  /// `patient_id` — la recherche résout donc vers un [CabinetPatient], pas un
  /// nom libre.
  Widget _buildPatientField(BuildContext context) {
    final selected = _selectedPatient;
    if (selected != null) {
      return InputDecorator(
        decoration: const InputDecoration(labelText: 'Patient *'),
        child: Row(
          key: const Key('patient_selected_row'),
          children: [
            Expanded(child: Text(selected.fullName)),
            IconButton(
              key: const Key('patient_selected_clear'),
              icon: const Icon(Icons.close),
              tooltip: 'Changer de patient',
              onPressed: () => setState(() {
                _selectedPatient = null;
                _patientQuery = '';
                _patientSearchCtrl.clear();
              }),
            ),
          ],
        ),
      );
    }

    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Patient *',
          style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 4),
        NubiaSearchBar(
          key: const Key('patient_search_field'),
          controller: _patientSearchCtrl,
          hint: 'Rechercher un patient par nom',
          onChanged: _onPatientQueryChanged,
        ),
        if (_patientQuery.trim().isNotEmpty) ...[
          const SizedBox(height: 4),
          if (_searchingPatients)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: LinearProgressIndicator(
                key: Key('patient_search_loading'),
              ),
            )
          else if (_patientsError != null)
            Text(
              _patientsError!,
              key: const Key('patient_search_error'),
              style: TextStyle(color: cs.error),
            )
          else if (_searchResults.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'Aucun patient trouvé',
                key: Key('patient_search_empty'),
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: SingleChildScrollView(
                key: const Key('patient_search_results'),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final p in _searchResults)
                      ListTile(
                        key: Key('patient_option_${p.id}'),
                        dense: true,
                        title: Text(p.fullName),
                        onTap: () => setState(() {
                          _selectedPatient = p;
                          _patientQuery = '';
                          _patientSearchCtrl.clear();
                        }),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasSlots = widget.availableSlots.isNotEmpty;
    final canCreate = hasSlots &&
        _selectedSlot != null &&
        _selectedPatient != null &&
        (!_addAssistantTask || _taskTitleCtrl.text.trim().isNotEmpty);

    return AlertDialog(
      title: const Text('Nouveau rendez-vous'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!hasSlots)
              const Text('Aucun créneau disponible cette semaine.')
            else ...[
              InputDecorator(
                decoration: const InputDecoration(labelText: 'Créneau'),
                child: DropdownButton<Slot>(
                  key: const Key('slot_picker_dropdown'),
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  value: _selectedSlot,
                  hint: const Text('Sélectionner un créneau'),
                  items: widget.availableSlots
                      .map((s) => DropdownMenuItem(
                            value: s,
                            child: Text(_slotLabel(s)),
                          ))
                      .toList(),
                  onChanged: (s) => setState(() => _selectedSlot = s),
                ),
              ),
              const SizedBox(height: 12),
              _buildPatientField(context),
              const SizedBox(height: 12),
              TextField(
                key: const Key('motif_field'),
                controller: _motifCtrl,
                decoration:
                    const InputDecoration(labelText: 'Motif (optionnel)'),
              ),
              const SizedBox(height: 12),
              CheckboxListTile(
                key: const Key('assistant_task_toggle'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Ajouter une tâche pour l\'assistante'),
                value: _addAssistantTask,
                onChanged: (checked) {
                  setState(() => _addAssistantTask = checked ?? false);
                  if (_addAssistantTask && _members.isEmpty) _loadMembers();
                },
              ),
              if (_addAssistantTask) ...[
                TextField(
                  key: const Key('assistant_task_title_field'),
                  controller: _taskTitleCtrl,
                  decoration:
                      const InputDecoration(labelText: 'Tâche à réaliser *'),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 12),
                if (_loadingMembers)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: LinearProgressIndicator(
                      key: Key('assistant_task_members_loading'),
                    ),
                  )
                else
                  InputDecorator(
                    decoration: const InputDecoration(labelText: 'Assigné à'),
                    child: DropdownButton<Member?>(
                      key: const Key('assistant_task_assignee_dropdown'),
                      isExpanded: true,
                      underline: const SizedBox.shrink(),
                      value: _taskAssignee,
                      hint: const Text('Personne (optionnel)'),
                      items: [
                        const DropdownMenuItem<Member?>(
                          value: null,
                          child: Text('Personne (optionnel)'),
                        ),
                        for (final member in _members)
                          DropdownMenuItem<Member?>(
                            value: member,
                            child: Text(member.fullName),
                          ),
                      ],
                      onChanged: (m) => setState(() => _taskAssignee = m),
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('cancel_appointment_button'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annuler'),
        ),
        if (hasSlots)
          FilledButton(
            key: const Key('create_appointment_button'),
            onPressed: canCreate
                ? () {
                    final slot = _selectedSlot!;
                    final patient = _selectedPatient!;
                    final motif = _motifCtrl.text.trim();
                    widget.onConfirm(
                      CabinetAppointment(
                        id: '',
                        cabinetId: slot.cabinetId,
                        patientId: patient.id,
                        patientName: patient.fullName,
                        practitionerId: slot.practitionerId,
                        practitionerName:
                            widget.practitioners[slot.practitionerId] ?? '',
                        startsAt: slot.startsAt,
                        duration: slot.duration,
                        motif: motif.isEmpty ? 'Consultation' : motif,
                        status: CabinetAppointmentStatus.requested,
                        // slot_id : champ obligatoire du contrat back.
                        slotId: slot.id,
                      ),
                      taskTitle:
                          _addAssistantTask ? _taskTitleCtrl.text.trim() : null,
                      taskAssigneeUserId:
                          _addAssistantTask ? _taskAssignee?.id : null,
                    );
                    Navigator.of(context).pop();
                  }
                : null,
            child: const Text('Créer'),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

String _initialsFrom(String? name) {
  if (name == null || name.trim().isEmpty) return '–';
  final parts = name.trim().split(RegExp(r'\s+'));
  if (parts.length == 1) {
    final p = parts.first;
    return (p.length <= 2 ? p : p.substring(0, 2)).toUpperCase();
  }
  return (parts.first.substring(0, 1) + parts.last.substring(0, 1))
      .toUpperCase();
}

/// Libellé de statut d'un RDV — mêmes règles que `app_practicien/.../
/// agenda_page.dart` (`_statusLabel`) pour rester cohérent entre apps, sans
/// dépendance croisée entre packages d'app.
String _statusLabel(AgendaEntry entry) {
  if (entry.isCancelled) return 'Annulé';
  if (entry.isDone) return 'Terminé';
  if (entry.isInProgress) return 'En cours';
  if (entry.isNoShow) return 'Absent';
  if (entry.isCheckedIn) return 'Arrivé';
  if (entry.isConfirmed) return 'Confirmé';
  if (entry.isPending) return 'À confirmer';
  return 'Réservé';
}

/// Variante de couleur associée à [_statusLabel].
StatusPillVariant _statusVariant(AgendaEntry entry) {
  if (entry.isCancelled || entry.isNoShow) return StatusPillVariant.error;
  if (entry.isDone) return StatusPillVariant.info;
  if (entry.isInProgress || entry.isCheckedIn) return StatusPillVariant.warning;
  if (entry.isConfirmed) return StatusPillVariant.success;
  if (entry.isPending) return StatusPillVariant.warning;
  return StatusPillVariant.info;
}

// ---------------------------------------------------------------------------

/// Volet latéral détail du RDV sélectionné (maquette design-v2,
/// `secretariat-agenda.png`, #5079) — remplace la carte qui grossissait :
/// porte l'identité, le statut et les actions (Confirmer / Marquer arrivé /
/// Annuler / Déplacer / Appeler) du RDV pointé dans la grille.
///
/// « Marquer arrivé » est l'action primaire du volet (#6411) : branchée sur
/// `POST /v1/cabinet/appointments/:id/checkin`, activée uniquement pour un
/// RDV `confirmed` (même garde que le back, cf. `cabinet_checkin_appointment`
/// dans `appointments_checkin.rs`).
///
/// « Annuler » (#7099) : branchée sur `POST /v1/cabinet/appointments/:id/cancel`,
/// activée pour un RDV `requested`/`confirmed`/`checked_in` (même périmètre
/// que `cancel_cabinet_appointment` côté back) — jusqu'ici aucune voie
/// cabinet n'existait, le seul repli étant de poser un `no_show` à la place
/// d'une annulation. Confirmation via dialogue (action destructrice,
/// notifie le patient).
///
/// « Appeler » résout le téléphone du patient via `GetCabinetPatientUseCase`
/// (#7048, même pattern que `devis_page.dart` — #6590) : `AgendaEntry` ne
/// porte que le `patientId`, le volet charge la fiche patient à l'ouverture
/// pour en tirer téléphone et couverture. « Créé le » vient de
/// `AgendaEntry.createdAt` (`appointment.created_at`, exposé par
/// `GET /cabinet/agenda`, #6697).
class _AgendaDetailPanel extends StatefulWidget {
  const _AgendaDetailPanel({
    required this.entry,
    required this.practitionerNames,
    required this.actionInProgress,
    required this.onClose,
    required this.onConfirm,
    required this.onCheckin,
    required this.onCancel,
    required this.onReschedule,
  });

  final AgendaEntry entry;
  final Map<String, String> practitionerNames;
  final bool actionInProgress;
  final VoidCallback onClose;
  final VoidCallback onConfirm;
  final VoidCallback onCheckin;
  final VoidCallback onCancel;
  final void Function(DateTime newStartsAt) onReschedule;

  @override
  State<_AgendaDetailPanel> createState() => _AgendaDetailPanelState();
}

class _AgendaDetailPanelState extends State<_AgendaDetailPanel> {
  CabinetPatient? _patient;

  static const _weekdays = [
    'Lundi',
    'Mardi',
    'Mercredi',
    'Jeudi',
    'Vendredi',
    'Samedi',
    'Dimanche',
  ];

  static const _months = [
    'janvier',
    'février',
    'mars',
    'avril',
    'mai',
    'juin',
    'juillet',
    'août',
    'septembre',
    'octobre',
    'novembre',
    'décembre',
  ];

  @override
  void initState() {
    super.initState();
    _loadPatient();
  }

  @override
  void didUpdateWidget(covariant _AgendaDetailPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.patientId != widget.entry.patientId) {
      _patient = null;
      _loadPatient();
    }
  }

  /// Résout téléphone et couverture via `GetCabinetPatientUseCase` (#7048) :
  /// `AgendaEntry` ne porte que le `patientId`, la fiche patient est servie
  /// par `GET /v1/cabinet/patients/:id`, déjà accessible au secrétariat
  /// (même pattern que `devis_page.dart`, #6590).
  Future<void> _loadPatient() async {
    final patientId = widget.entry.patientId;
    if (patientId == null) return;
    final result = await GetIt.instance<GetCabinetPatientUseCase>()(
      patientId,
    );
    if (!mounted) return;
    result.fold(
      (_) {},
      (patient) => setState(() => _patient = patient),
    );
  }

  String get _dateRangeLabel {
    // Conversion via `.toLocal()` avant de lire heure/minute — évite le
    // piège UTC #3856 (les `DateTime` remontés par l'API sont en UTC).
    final start = widget.entry.startsAt.toLocal();
    final end = widget.entry.endsAt.toLocal();
    final weekday = _weekdays[start.weekday - 1];
    final month = _months[start.month - 1];
    final startTime =
        '${start.hour.toString().padLeft(2, '0')}:${start.minute.toString().padLeft(2, '0')}';
    final endTime =
        '${end.hour.toString().padLeft(2, '0')}:${end.minute.toString().padLeft(2, '0')}';
    return '$weekday ${start.day} $month · $startTime – $endTime';
  }

  /// `created_at` du RDV (`appointment.created_at`, #6697) — jour/mois
  /// uniquement, même format court que la maquette (« 04/08 »).
  String get _createdAtLabel {
    final createdAt = widget.entry.createdAt;
    if (createdAt == null) return '—';
    final local = createdAt.toLocal();
    return '${local.day.toString().padLeft(2, '0')}/'
        '${local.month.toString().padLeft(2, '0')}';
  }

  Future<void> _pickReschedule(BuildContext context) async {
    final newStartsAt = await showDialog<DateTime>(
      context: context,
      builder: (_) => _RescheduleDialog(initialStart: widget.entry.startsAt),
    );
    if (newStartsAt != null) widget.onReschedule(newStartsAt);
  }

  /// Confirmation avant annulation (#7099) — action destructrice qui notifie
  /// le patient, même précaution qu'un dialogue de suppression classique.
  Future<void> _confirmCancel(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Annuler le rendez-vous ?'),
        content: Text(
          'Le patient ${widget.entry.patientName ?? ''} sera notifié de '
          "l'annulation.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Garder le rendez-vous'),
          ),
          FilledButton(
            key: const Key('confirm_cancel_appointment_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Annuler le rendez-vous'),
          ),
        ],
      ),
    );
    if (confirmed == true) widget.onCancel();
  }

  Widget _kv(BuildContext context, String label, String value) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          Text(value, style: textTheme.bodyMedium),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;

    final entry = widget.entry;
    final practitionerName = entry.practitionerName.isNotEmpty
        ? entry.practitionerName
        : (widget.practitionerNames[entry.practitionerId] ?? '—');

    final subtitleParts = <String>[
      if (entry.motif != null && entry.motif!.isNotEmpty) entry.motif!,
      '${entry.duration.inMinutes} min',
    ];

    final phone = _patient?.phone;
    final hasPhone = phone != null && phone.isNotEmpty;
    final amc = _patient?.mutuelleAmc;
    final coverage = (amc == null || amc.isEmpty)
        ? '—'
        : (_patient!.mutuelleTiersPayant ? '$amc · tiers payant' : amc);

    return Container(
      key: Key('agenda_detail_panel_${entry.id}'),
      width: 296,
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(left: BorderSide(color: tokens.borderDefault)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.event, size: 18, color: cs.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_dateRangeLabel, style: textTheme.titleSmall),
                ),
                IconButton(
                  key: const Key('agenda_detail_close'),
                  icon: const Icon(Icons.close),
                  tooltip: 'Fermer',
                  onPressed: widget.onClose,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                NubiaAvatar(
                  initials: _initialsFrom(entry.patientName),
                  radius: 24,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        entry.patientName ?? 'Patient',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleMedium?.copyWith(
                          color: cs.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        subtitleParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            StatusPill(
              label: _statusLabel(entry),
              variant: _statusVariant(entry),
            ),
            const SizedBox(height: 16),
            _kv(context, 'Praticien', practitionerName),
            _kv(context, 'Téléphone', hasPhone ? phone : '—'),
            _kv(context, 'Créé le', _createdAtLabel),
            _kv(context, 'Couverture', coverage),
            const SizedBox(height: 8),
            if (entry.isPending)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: SizedBox(
                  width: double.infinity,
                  child: NubiaButton(
                    key: Key('confirm_${entry.id}'),
                    label: 'Confirmer',
                    icon: Icons.check,
                    onPressed:
                        widget.actionInProgress ? null : widget.onConfirm,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SizedBox(
                width: double.infinity,
                child: NubiaButton(
                  key: Key('checkin_${entry.id}'),
                  label: 'Marquer arrivé',
                  icon: Icons.how_to_reg,
                  // Action nº1 du comptoir (#6411) : n'a de sens que sur un
                  // RDV confirmé — même garde que `cabinet_checkin_appointment`
                  // côté back (409 invalid_status sinon).
                  onPressed: (widget.actionInProgress || !entry.isConfirmed)
                      ? null
                      : widget.onCheckin,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SizedBox(
                width: double.infinity,
                child: NubiaButton(
                  key: Key('reschedule_${entry.id}'),
                  label: 'Déplacer',
                  icon: Icons.edit_calendar,
                  variant: NubiaButtonVariant.secondary,
                  onPressed: widget.actionInProgress
                      ? null
                      : () => _pickReschedule(context),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SizedBox(
                width: double.infinity,
                child: NubiaButton(
                  key: Key('cancel_${entry.id}'),
                  label: 'Annuler',
                  icon: Icons.event_busy,
                  variant: NubiaButtonVariant.destructive,
                  // #7099 : même périmètre de statuts sources que
                  // `cancel_cabinet_appointment` côté back — un RDV déjà
                  // terminé/annulé/absent n'a plus rien à annuler.
                  onPressed: (widget.actionInProgress ||
                          !(entry.isPending ||
                              entry.isConfirmed ||
                              entry.isCheckedIn))
                      ? null
                      : () => _confirmCancel(context),
                ),
              ),
            ),
            SizedBox(
              width: double.infinity,
              // #7048 : le numéro est résolu depuis la fiche patient
              // (`_loadPatient`) — grisé seulement tant qu'il est réellement
              // indisponible, jamais en dur.
              child: NubiaButton(
                key: Key('call_${entry.id}'),
                label: 'Appeler',
                icon: Icons.call,
                variant: NubiaButtonVariant.tertiary,
                onPressed: hasPhone
                    ? () async {
                        final called = await callPhoneNumber(phone);
                        if (!called && context.mounted) {
                          showCallFailureSnackbar(context, phone);
                        }
                      }
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Dialogue « Déplacer » (maquette design-v2, #5079) : choix d'une nouvelle
/// date/heure puis dispatch de [AgendaAppointmentRescheduleRequested] (event
/// existant, agenda_event.dart) — même pattern date/heure que
/// `bookable_slots/create_slot_dialog.dart`.
class _RescheduleDialog extends StatefulWidget {
  const _RescheduleDialog({required this.initialStart});

  final DateTime initialStart;

  @override
  State<_RescheduleDialog> createState() => _RescheduleDialogState();
}

class _RescheduleDialogState extends State<_RescheduleDialog> {
  late DateTime _date = DateTime(
    widget.initialStart.year,
    widget.initialStart.month,
    widget.initialStart.day,
  );
  late TimeOfDay _time = TimeOfDay(
    hour: widget.initialStart.hour,
    minute: widget.initialStart.minute,
  );

  String _formatDate(DateTime d) => '${d.day.toString().padLeft(2, '0')}/'
      '${d.month.toString().padLeft(2, '0')}/'
      '${d.year}';

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Déplacer le rendez-vous'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            key: const Key('reschedule_date_tile'),
            leading: const Icon(Icons.calendar_today),
            title: Text(_formatDate(_date)),
            subtitle: const Text('Date'),
            onTap: () async {
              final picked = await showDatePicker(
                context: context,
                initialDate: _date,
                firstDate: DateTime.now().subtract(const Duration(days: 365)),
                lastDate: DateTime.now().add(const Duration(days: 365)),
              );
              if (picked != null) setState(() => _date = picked);
            },
          ),
          ListTile(
            key: const Key('reschedule_time_tile'),
            leading: const Icon(Icons.access_time),
            title: Text(_time.format(context)),
            subtitle: const Text('Heure'),
            onTap: () async {
              final picked =
                  await showTimePicker(context: context, initialTime: _time);
              if (picked != null) setState(() => _time = picked);
            },
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Annuler'),
        ),
        FilledButton(
          key: const Key('confirm_reschedule_button'),
          onPressed: () => Navigator.of(context).pop(
            DateTime(
              _date.year,
              _date.month,
              _date.day,
              _time.hour,
              _time.minute,
            ),
          ),
          child: const Text('Déplacer'),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Rectangle au bord pointillé (maquette design-v2, créneau libre `.free`,
/// #5077) — Flutter n'a pas de `BorderStyle.dashed` natif, d'où ce
/// `CustomPainter` minimal plutôt qu'une dépendance externe pour un seul
/// usage.
class _DashedRectBox extends StatelessWidget {
  const _DashedRectBox({required this.child, this.borderRadius = 8});

  final Widget child;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _DashedRectPainter(
        color: NubiaColors.n300,
        radius: borderRadius,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: Container(color: Colors.white, child: child),
      ),
    );
  }
}

class _DashedRectPainter extends CustomPainter {
  _DashedRectPainter({required this.color, this.radius = 8});

  final Color color;
  final double radius;

  static const _dashWidth = 4.0;
  static const _dashSpace = 3.0;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;
    final rrect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Radius.circular(radius),
    );
    final outline = Path()..addRRect(rrect);
    final dashPath = Path();
    for (final metric in outline.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        dashPath.addPath(
          metric.extractPath(distance, distance + _dashWidth),
          Offset.zero,
        );
        distance += _dashWidth + _dashSpace;
      }
    }
    canvas.drawPath(dashPath, paint);
  }

  @override
  bool shouldRepaint(covariant _DashedRectPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}

// ---------------------------------------------------------------------------

/// Pastille + libellé d'une entrée de légende (couleur unie, ex. praticien ou
/// « À confirmer » — le créneau libre garde son propre rendu pointillé via
/// [_DashedRectBox], cf. [_AgendaFootLegend]).
class _LegendDot extends StatelessWidget {
  const _LegendDot({super.key, required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// Légende de pied de grille (maquette design-v2, #5074/#5077) : associe
/// chaque couleur de bloc RDV (émeraude/sable/neutre, [_practitionerBlockStyle])
/// à un nom de praticien du roster complet (#4666 — un praticien sans RDV
/// cette semaine, ex. Dr Nadeau, reste dans la légende), plus l'état
/// « à confirmer » et le créneau libre pointillé (#5077, affiché seulement si
/// la semaine en contient un).
class _AgendaFootLegend extends StatelessWidget {
  const _AgendaFootLegend({
    required this.practitioners,
    required this.showFreeSlotHint,
  });

  final Map<String, String> practitioners;
  final bool showFreeSlotHint;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final entries = practitioners.entries.toList(growable: false);

    return Padding(
      key: const Key('agenda_foot_legend'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Wrap(
        spacing: 16,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final p in entries)
            _LegendDot(
              key: Key('agenda_legend_practitioner_${p.key}'),
              color: _practitionerBlockStyle(p.key, practitioners).border,
              label: p.value,
            ),
          _LegendDot(
            key: const Key('agenda_legend_pending'),
            color: tokens.warningFg,
            label: 'À confirmer',
          ),
          if (showFreeSlotHint)
            Row(
              key: const Key('agenda_free_slot_legend'),
              mainAxisSize: MainAxisSize.min,
              children: [
                _DashedRectBox(
                  borderRadius: 3,
                  child: const SizedBox(width: 14, height: 14),
                ),
                const SizedBox(width: 8),
                Text(
                  'Créneau libre — cliquer pour réserver',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          const _AgendaKeyboardShortcuts(),
        ],
      ),
    );
  }
}

/// Rappel des raccourcis clavier en pied de grille (maquette design-v2, `.kb`
/// — #6417) : les raccourcis eux-mêmes existent déjà (`_handleKey`), seul
/// leur affichage manquait, laissant un poste de secrétariat sans moyen de
/// les découvrir.
class _AgendaKeyboardShortcuts extends StatelessWidget {
  const _AgendaKeyboardShortcuts();

  static const _entries = [
    ('← →', 'semaine'),
    ('↑ ↓', 'RDV'),
    ('⏎', 'confirmer'),
    ('⌘K', 'commandes'),
  ];

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Wrap(
      key: const Key('agenda_keyboard_shortcuts'),
      spacing: 12,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final entry in _entries)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _KbdBadge(entry.$1),
              const SizedBox(width: 4),
              Text(
                entry.$2,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
      ],
    );
  }
}

/// Pastille façon touche clavier (`.kbd` de la maquette).
class _KbdBadge extends StatelessWidget {
  const _KbdBadge(this.label);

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

// ---------------------------------------------------------------------------

/// Couleur de bloc RDV par praticien (maquette design-v2, pied de grille,
/// #5074) : fond/bord/texte pour le 1er praticien du roster (émeraude), le
/// 2e (sable), au-delà (neutre) — la maquette fixe explicitement « Dr
/// Rousseau = émeraude, Dr Lefèvre = sable », ce qui exige un rang plutôt
/// qu'un hash. #6779 : les pastilles de filtre réutilisent désormais ce même
/// rang (`border`) plutôt que [practitionerColor] (pastille #5168, cyclique
/// par hash), pour que filtre/légende/blocs restent cohérents sur cet écran.
/// `practitionerColor` reste la source correcte pour les écrans sans roster
/// ordonné (ex. `waiting_room_page.dart`), où le rang n'a pas de sens.
class _PractitionerBlockStyle {
  const _PractitionerBlockStyle({
    required this.background,
    required this.border,
    required this.text,
  });

  final Color background;
  final Color border;
  final Color text;
}

const _practitionerBlockStyles = [
  _PractitionerBlockStyle(
    background: NubiaColors.brand50,
    border: NubiaColors.brand600,
    text: NubiaColors.brand800,
  ),
  _PractitionerBlockStyle(
    background: NubiaColors.sand50,
    border: NubiaColors.sand500,
    text: NubiaColors.sand700,
  ),
];

const _practitionerNeutralBlockStyle = _PractitionerBlockStyle(
  background: NubiaColors.n50,
  border: NubiaColors.n300,
  text: NubiaColors.n700,
);

/// Style de bloc pour `practitionerId`, dérivé de son rang dans
/// `practitionerNames` (roster, #4666) — même roster/ordre que la légende de
/// pied de grille, pour que couleur de bloc et couleur de légende
/// correspondent toujours. Stable d'une semaine à l'autre tant que l'ordre du
/// roster ne change pas côté back.
_PractitionerBlockStyle _practitionerBlockStyle(
  String practitionerId,
  Map<String, String> practitionerNames,
) {
  final index =
      practitionerNames.keys.toList(growable: false).indexOf(practitionerId);
  if (index < 0 || index >= _practitionerBlockStyles.length) {
    return _practitionerNeutralBlockStyle;
  }
  return _practitionerBlockStyles[index];
}

// ---------------------------------------------------------------------------
// Grille semaine (#5069/#6387) — gouttière d'heures + 7 colonnes de jours,
// avec les RDV rendus en blocs positionnés sur l'échelle horaire et les
// créneaux libres bookables en pastilles cliquables (#5077).
// ---------------------------------------------------------------------------

/// Échelle horaire de la grille (maquette design-v2, `secretariat-agenda.png`,
/// `.gut`/`.dcol`) : 1 heure = 56 px, plage affichée 08:00 → 19:00, gouttière
/// de 52 px, 7 colonnes de jours (Lun→Dim, #7778 : le back charge bien les
/// sept jours de la semaine — `agenda_bloc.dart`, `to: weekStart + 7 jours` —
/// et une ronde/garde peut poser des RDV un dimanche ; les tronquer à 6
/// colonnes les rendait chargés mais injoignables depuis la grille).
const _agendaGutterWidth = 52.0;
const _agendaHourHeight = 56.0;
const _agendaStartHour = 8;
const _agendaEndHour = 19;
const _agendaDayCount = 7;
const _agendaPxPerMinute = _agendaHourHeight / 60;

/// Plages non travaillées (`.pause` de la maquette, #8873) : pause déjeuner
/// commune aux jours ouvrés, fermeture de l'après-midi le samedi, fermeture
/// complète le dimanche. Codé en dur comme le reste de l'échelle horaire
/// ci-dessus — le cabinet n'a pas encore d'horaires configurables côté
/// back, cf. `agenda_bloc.dart` / #7778.
const _agendaLunchBreakStartHour = 12.0;
const _agendaLunchBreakEndHour = 13.5;
const _agendaSaturdayClosesAtHour = 11.0;

/// Hauteur mini d'un bloc RDV (#8861) : en dessous, nom + motif empilés
/// (cf. [_AgendaEntryBlock]) sont rognés avant même d'atteindre une seule
/// ligne lisible. Alignée sur le bloc de 30 min (28 px) déjà cité comme
/// référence ligne ~2784 — un RDV plus court reste dessiné à sa hauteur
/// réelle pour le `top` mais sa carte ne descend jamais sous ce plancher.
const _agendaMinBlockHeight = _agendaHourHeight / 2;

double get _agendaGridHeight =>
    (_agendaEndHour - _agendaStartHour) * _agendaHourHeight;

/// Bande non travaillée (`.pause` de la maquette) : position/hauteur en px
/// sur l'échelle [_agendaHourHeight], mêmes bornes top/height qu'un bloc
/// RDV mais sans rapport avec [_AgendaBlockGeometry] (pas de RDV derrière).
class _PauseBand {
  const _PauseBand({required this.top, required this.height});
  final double top;
  final double height;
}

/// Bandes `.pause` à peindre pour un jour de semaine donné
/// (`DateTime.weekday`, 1=lundi) — #8873 : dimanche entièrement fermé,
/// samedi fermé après [_agendaSaturdayClosesAtHour], tous les autres jours
/// la pause déjeuner.
List<_PauseBand> _pauseBandsFor(int weekday) {
  double top(double hour) => (hour - _agendaStartHour) * _agendaHourHeight;
  double height(double startHour, double endHour) =>
      (endHour - startHour) * _agendaHourHeight;
  if (weekday == DateTime.sunday) {
    return [_PauseBand(top: 0, height: _agendaGridHeight)];
  }
  if (weekday == DateTime.saturday) {
    return [
      _PauseBand(
        top: top(_agendaSaturdayClosesAtHour),
        height: height(_agendaSaturdayClosesAtHour, _agendaEndHour.toDouble()),
      ),
    ];
  }
  return [
    _PauseBand(
      top: top(_agendaLunchBreakStartHour),
      height: height(_agendaLunchBreakStartHour, _agendaLunchBreakEndHour),
    ),
  ];
}

/// Position verticale (haut/hauteur en px) d'un bloc sur l'échelle horaire
/// 08:00→19:00, en heure locale (`.toLocal()` — piège UTC #3856, les
/// `DateTime` remontés par l'API sont en UTC). L'intervalle est rogné aux
/// bornes de la grille (ex. un RDV commençant à 07:30 s'affiche depuis
/// 08:00) ; `null` si l'intervalle ne recoupe pas la plage affichée du tout
/// (ex. un RDV à 21:13, hors grille — toujours compté en en-tête, cf.
/// `_countFor`, et signalé par [_AgendaOffGridBanner] plutôt que
/// silencieusement omis, #8146).
class _AgendaBlockGeometry {
  const _AgendaBlockGeometry({
    required this.top,
    required this.height,
    required this.rawHeight,
  });
  final double top;
  final double height;

  /// Hauteur réelle (avant plancher #8861), en px — sert uniquement à
  /// [_layoutLanes] pour détecter un vrai chevauchement temporel : le
  /// plancher est un correctif de dessin, il ne doit pas faire apparaître
  /// de faux conflits entre RDV disjoints mais courts (#8870).
  final double rawHeight;
}

_AgendaBlockGeometry? _agendaBlockGeometry(DateTime startsAt, DateTime endsAt) {
  final start = startsAt.toLocal();
  final end = endsAt.toLocal();
  const gridStartMin = _agendaStartHour * 60;
  const gridEndMin = _agendaEndHour * 60;
  final startMin = start.hour * 60 + start.minute;
  final endMin = end.hour * 60 + end.minute;
  if (endMin <= gridStartMin || startMin >= gridEndMin) return null;
  final clampedStart = startMin < gridStartMin ? gridStartMin : startMin;
  final clampedEnd = endMin > gridEndMin ? gridEndMin : endMin;
  final rawHeight = (clampedEnd - clampedStart) * _agendaPxPerMinute;
  return _AgendaBlockGeometry(
    top: (clampedStart - gridStartMin) * _agendaPxPerMinute,
    height: rawHeight < _agendaMinBlockHeight ? _agendaMinBlockHeight : rawHeight,
    rawHeight: rawHeight,
  );
}

/// Côté de la grille 08:00→19:00 sur lequel retombe un RDV que
/// [_agendaBlockGeometry] refuse de dessiner (#8146) — sert à grouper ces
/// RDV dans un repère « N hors plage » au lieu de les faire disparaître.
enum _OffGridSide { before, after }

_OffGridSide? _agendaOffGridSide(DateTime startsAt, DateTime endsAt) {
  final start = startsAt.toLocal();
  final end = endsAt.toLocal();
  const gridStartMin = _agendaStartHour * 60;
  const gridEndMin = _agendaEndHour * 60;
  final startMin = start.hour * 60 + start.minute;
  final endMin = end.hour * 60 + end.minute;
  if (endMin <= gridStartMin) return _OffGridSide.before;
  if (startMin >= gridEndMin) return _OffGridSide.after;
  return null;
}

/// Grille semaine : une colonne par jour (`weekStart` + 0..6), positionnée
/// sur l'échelle horaire ci-dessus. [entries] alimente à la fois le compteur
/// par colonne (`.c` de la maquette) et les blocs RDV ; [freeSlots] les
/// pastilles de créneau libre (#5077).
class _AgendaWeekGrid extends StatelessWidget {
  const _AgendaWeekGrid({
    required this.weekStart,
    required this.entries,
    required this.freeSlots,
    required this.practitionerNames,
    required this.selectedEntryId,
    required this.onEntryTap,
    required this.onSlotTap,
  });

  final DateTime weekStart;
  final List<AgendaEntry> entries;
  final List<Slot> freeSlots;
  final Map<String, String> practitionerNames;
  final String? selectedEntryId;
  final void Function(String entryId) onEntryTap;
  final void Function(Slot slot) onSlotTap;

  List<DateTime> get _days => [
        for (var i = 0; i < _agendaDayCount; i++)
          DateTime(weekStart.year, weekStart.month, weekStart.day + i),
      ];

  bool _isSameDay(DateTime a, DateTime day) {
    final local = a.toLocal();
    return local.year == day.year &&
        local.month == day.month &&
        local.day == day.day;
  }

  int _countFor(DateTime day) => entries
      .where((e) => !e.isFree && !e.isCancelled && _isSameDay(e.startsAt, day))
      .length;

  List<AgendaEntry> _entriesFor(DateTime day) => entries
      .where((e) => !e.isFree && !e.isCancelled && _isSameDay(e.startsAt, day))
      .toList(growable: false);

  List<Slot> _slotsFor(DateTime day) => freeSlots
      .where((s) => _isSameDay(s.startsAt, day))
      .toList(growable: false);

  /// RDV du jour qui tombent hors de la plage 08:00→19:00 côté [side]
  /// (#8146) — ceux que [_agendaBlockGeometry] refuse de dessiner.
  List<AgendaEntry> _offGridFor(DateTime day, _OffGridSide side) =>
      _entriesFor(day)
          .where((e) => _agendaOffGridSide(e.startsAt, e.endsAt) == side)
          .toList(growable: false)
        ..sort((a, b) => a.startsAt.compareTo(b.startsAt));

  /// Jour courant (maquette design-v2, `.dh.now`/`.dcol.now` — #6417) :
  /// comparé en date locale, indépendamment de l'heure.
  bool _isToday(DateTime day) {
    final now = DateTime.now();
    return day.year == now.year && day.month == now.month && day.day == now.day;
  }

  @override
  Widget build(BuildContext context) {
    final days = _days;
    final beforeGrid = [for (final day in days) _offGridFor(day, _OffGridSide.before)];
    final afterGrid = [for (final day in days) _offGridFor(day, _OffGridSide.after)];
    final hasBefore = beforeGrid.any((l) => l.isNotEmpty);
    final hasAfter = afterGrid.any((l) => l.isNotEmpty);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const SizedBox(width: _agendaGutterWidth),
            for (final day in days)
              Expanded(
                child: _DayColumnHeader(
                  key: Key('agenda_day_header_${_dayKey(day)}'),
                  day: day,
                  count: _countFor(day),
                  isToday: _isToday(day),
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        // #8146 : repère « N hors plage ↑ » pour les RDV que la grille
        // 08:00→19:00 ne dessine pas — sans cette ligne, un RDV avant 08:00
        // était compté dans l'en-tête ci-dessus mais introuvable et
        // inatteignable depuis l'agenda. N'occupe de la place que les
        // semaines où au moins un jour en a (cas rare).
        if (hasBefore)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                const SizedBox(width: _agendaGutterWidth),
                for (var i = 0; i < days.length; i++)
                  Expanded(
                    child: _AgendaOffGridBanner(
                      key: Key('agenda_offgrid_before_${_dayKey(days[i])}'),
                      side: _OffGridSide.before,
                      entries: beforeGrid[i],
                      onEntryTap: onEntryTap,
                    ),
                  ),
              ],
            ),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _HourGutter(key: Key('agenda_hour_gutter')),
            for (var i = 0; i < days.length; i++)
              Expanded(
                child: _DayColumn(
                  key: Key('agenda_day_column_${_dayKey(days[i])}'),
                  showRightBorder: i < days.length - 1,
                  entries: _entriesFor(days[i]),
                  freeSlots: _slotsFor(days[i]),
                  practitionerNames: practitionerNames,
                  selectedEntryId: selectedEntryId,
                  onEntryTap: onEntryTap,
                  onSlotTap: onSlotTap,
                  isToday: _isToday(days[i]),
                  weekday: days[i].weekday,
                ),
              ),
          ],
        ),
        if (hasAfter)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              children: [
                const SizedBox(width: _agendaGutterWidth),
                for (var i = 0; i < days.length; i++)
                  Expanded(
                    child: _AgendaOffGridBanner(
                      key: Key('agenda_offgrid_after_${_dayKey(days[i])}'),
                      side: _OffGridSide.after,
                      entries: afterGrid[i],
                      onEntryTap: onEntryTap,
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// En-tête de colonne jour (`.dhead`/`.dh` de la maquette) : jour abrégé en
/// capitales + numéro du jour (calculés depuis `weekStart` — donc une date
/// réelle, corrigeant le défaut « une semaine sans une seule date »), puis
/// compteur d'entrées du jour aligné à droite (`.c`).
class _DayColumnHeader extends StatelessWidget {
  const _DayColumnHeader({
    super.key,
    required this.day,
    required this.count,
    required this.isToday,
  });

  final DateTime day;
  final int count;
  final bool isToday;

  static const _weekdayAbbrevs = [
    'LUN',
    'MAR',
    'MER',
    'JEU',
    'VEN',
    'SAM',
    'DIM',
  ];

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      color: isToday ? NubiaColors.brand50 : null,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '${_weekdayAbbrevs[day.weekday - 1]} ',
                    style: textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: isToday ? NubiaColors.brand700 : NubiaColors.n700,
                    ),
                  ),
                  TextSpan(
                    text: '${day.day}',
                    style: textTheme.labelSmall?.copyWith(
                      color: isToday ? NubiaColors.brand800 : NubiaColors.n500,
                    ),
                  ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            '$count',
            key: Key('agenda_day_count_${_dayKey(day)}'),
            style: textTheme.labelSmall?.copyWith(
              color: NubiaColors.n400,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Repère « N hors plage ↑/↓ » (#8146) : rendu uniquement quand [entries]
/// n'est pas vide, pour un RDV du jour que la grille 08:00→19:00 ne peut pas
/// dessiner. Un seul RDV se sélectionne directement au clic (même geste
/// qu'un bloc de la grille, cf. `onEntryTap`) ; plusieurs ouvrent un menu
/// pour choisir lequel atteindre.
class _AgendaOffGridBanner extends StatelessWidget {
  const _AgendaOffGridBanner({
    super.key,
    required this.side,
    required this.entries,
    required this.onEntryTap,
  });

  final _OffGridSide side;
  final List<AgendaEntry> entries;
  final void Function(String entryId) onEntryTap;

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) return const SizedBox.shrink();
    final isBefore = side == _OffGridSide.before;
    final boundHour = isBefore ? _agendaStartHour : _agendaEndHour;
    final label = '${entries.length} hors plage ${isBefore ? '↑' : '↓'}';
    final icon = isBefore ? Icons.arrow_upward : Icons.arrow_downward;
    if (entries.length == 1) {
      final entry = entries.single;
      return _OffGridBannerChip(
        icon: icon,
        label: label,
        tooltip:
            '${entry.startsAt.toLocal().hour.toString().padLeft(2, '0')}:'
            '${entry.startsAt.toLocal().minute.toString().padLeft(2, '0')}'
            ' — ${entry.patientName ?? 'Patient'}',
        onTap: () => onEntryTap(entry.id),
      );
    }
    return PopupMenuButton<String>(
      tooltip: '',
      onSelected: onEntryTap,
      itemBuilder: (context) => [
        for (final entry in entries)
          PopupMenuItem<String>(
            value: entry.id,
            child: Text(
              '${entry.startsAt.toLocal().hour.toString().padLeft(2, '0')}:'
              '${entry.startsAt.toLocal().minute.toString().padLeft(2, '0')}'
              ' · ${entry.patientName ?? 'Patient'}',
            ),
          ),
      ],
      child: _OffGridBannerChip(
        icon: icon,
        label: label,
        tooltip:
            '${entries.length} RDV ${isBefore ? 'avant' : 'après'} '
            '${boundHour.toString().padLeft(2, '0')}:00',
      ),
    );
  }
}

/// Puce visuelle du repère hors-plage (voir [_AgendaOffGridBanner]) —
/// tappable directement si [onTap] est fourni (cas RDV unique), simple
/// contenu visuel sinon (cas multiple, rendu tappable par le
/// `PopupMenuButton` ambiant).
class _OffGridBannerChip extends StatelessWidget {
  const _OffGridBannerChip({
    required this.icon,
    required this.label,
    required this.tooltip,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final content = Container(
      margin: const EdgeInsets.symmetric(horizontal: 3),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: NubiaColors.sand50,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: NubiaColors.sand500),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: NubiaColors.sand700),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: NubiaColors.sand700,
              ),
            ),
          ),
        ],
      ),
    );
    final tooltipped = Tooltip(message: tooltip, child: content);
    if (onTap == null) return tooltipped;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: tooltipped,
      ),
    );
  }
}

/// Gouttière d'heures (`.gut` de la maquette) : graduations 08:00 → 19:00,
/// une par heure, chiffres tabulaires (`tabular-nums`), fond `--n50`.
class _HourGutter extends StatelessWidget {
  const _HourGutter({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: _agendaGutterWidth,
      height: _agendaGridHeight,
      color: NubiaColors.n50,
      child: Stack(
        // `Clip.none` : la dernière graduation (19:00) est ancrée au bord bas
        // de la grille — son texte déborderait légèrement d'un Stack aux
        // bords stricts (Clip.hardEdge, défaut), sans conséquence puisque
        // rien d'interactif ne vit dans ce débord.
        clipBehavior: Clip.none,
        children: [
          for (var h = _agendaStartHour; h <= _agendaEndHour; h++)
            Positioned(
              top: (h - _agendaStartHour) * _agendaHourHeight - 7,
              right: 6,
              child: Text(
                '${h.toString().padLeft(2, '0')}:00',
                style: const TextStyle(
                  fontSize: 11,
                  color: NubiaColors.n400,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Fond d'une colonne jour (`.dcol` de la maquette) : graduations 30 min
/// légères (`--n100`) et 1 h plus marquées (`--n200`), même échelle que
/// [_agendaHourHeight] (maquette : `repeating-linear-gradient … 55px 56px`
/// pour les heures, `27px 28px` pour les demi-heures). Bordure verticale
/// `--n200` entre colonnes, hachure `.pause` (#8873, [_pauseBandsFor]) pour
/// la pause déjeuner / les jours ou demi-journées fermés.
class _DayColumn extends StatelessWidget {
  const _DayColumn({
    super.key,
    required this.showRightBorder,
    required this.entries,
    required this.freeSlots,
    required this.practitionerNames,
    required this.selectedEntryId,
    required this.onEntryTap,
    required this.onSlotTap,
    required this.isToday,
    required this.weekday,
  });

  final bool showRightBorder;
  final List<AgendaEntry> entries;
  final List<Slot> freeSlots;
  final Map<String, String> practitionerNames;
  final String? selectedEntryId;
  final void Function(String entryId) onEntryTap;
  final void Function(Slot slot) onSlotTap;
  final bool isToday;

  /// `DateTime.weekday` (1=lundi…7=dimanche) du jour affiché par cette
  /// colonne — sert uniquement à [_pauseBandsFor].
  final int weekday;

  @override
  Widget build(BuildContext context) {
    final practitionerOrder = practitionerNames.keys.toList(growable: false);
    final items = <_LaneItem>[];
    for (final entry in entries) {
      final geometry = _agendaBlockGeometry(entry.startsAt, entry.endsAt);
      if (geometry == null) continue;
      items.add(_LaneItem(
        top: geometry.top,
        height: geometry.height,
        rawHeight: geometry.rawHeight,
        rank: _practitionerRank(entry.practitionerId, practitionerOrder),
        order: items.length,
        child: _AgendaEntryBlock(
          key: Key('entry_${entry.id}'),
          entry: entry,
          practitionerStyle:
              _practitionerBlockStyle(entry.practitionerId, practitionerNames),
          selected: entry.id == selectedEntryId,
          onTap: () => onEntryTap(entry.id),
        ),
      ));
    }
    for (final slot in freeSlots) {
      final geometry = _agendaBlockGeometry(slot.startsAt, slot.endsAt);
      if (geometry == null) continue;
      items.add(_LaneItem(
        top: geometry.top,
        height: geometry.height,
        rawHeight: geometry.rawHeight,
        rank: _practitionerRank(slot.practitionerId, practitionerOrder),
        order: items.length,
        child: _AgendaFreeSlotPill(
          key: Key('agenda_free_slot_${slot.id}'),
          slot: slot,
          onTap: () => onSlotTap(slot),
        ),
      ));
    }

    // #6395/#6393 : deux blocs qui se recouvrent dans le temps (RDV + pastille
    // de créneau libre d'un autre praticien, ex.) sont désormais répartis en
    // couloirs plutôt qu'empilés en `left: 0, right: 0` (le dernier peint
    // masquait systématiquement les autres). Les blocs qui ne se chevauchent
    // pas gardent la pleine largeur, comme avant.
    final blocks = [
      for (final laid in _layoutLanes(items))
        Positioned(
          top: laid.item.top,
          height: laid.item.height,
          left: 0,
          right: 0,
          child: laid.columns <= 1
              ? laid.item.child
              : Align(
                  alignment: Alignment(
                    laid.columns > 1
                        ? (2 * laid.columnIndex / (laid.columns - 1)) - 1
                        : 0,
                    0,
                  ),
                  child: FractionallySizedBox(
                    widthFactor: 1 / laid.columns,
                    child: laid.item.child,
                  ),
                ),
        ),
    ];

    final nowLineTop = isToday ? _currentTimeGridTop() : null;
    final pauseBands = _pauseBandsFor(weekday);

    return Container(
      height: _agendaGridHeight,
      decoration: BoxDecoration(
        color: isToday ? NubiaColors.brand50 : null,
        border: showRightBorder
            ? const Border(right: BorderSide(color: NubiaColors.n200))
            : null,
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          const Positioned.fill(
            child: CustomPaint(
              size: Size.infinite,
              painter: _DayColumnGridPainter(),
            ),
          ),
          for (final band in pauseBands)
            Positioned(
              top: band.top,
              height: band.height,
              left: 0,
              right: 0,
              child: const CustomPaint(
                size: Size.infinite,
                painter: _PauseHatchPainter(),
              ),
            ),
          ...blocks,
          if (nowLineTop != null) _NowLine(top: nowLineTop),
        ],
      ),
    );
  }
}

/// Ligne d'heure courante (`.nowline` de la maquette) : uniquement dans la
/// colonne du jour, positionnée par [_currentTimeGridTop] sur la même échelle
/// que [_agendaBlockGeometry].
class _NowLine extends StatelessWidget {
  const _NowLine({required this.top});

  final double top;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Positioned(
      key: const Key('agenda_now_line'),
      top: top - 0.75,
      left: 0,
      right: 0,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(height: 1.5, color: tokens.dangerFg),
          Positioned(
            left: -4,
            top: -3.25,
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: tokens.dangerFg,
                shape: BoxShape.circle,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Position verticale de l'heure courante sur l'échelle 08:00→19:00
/// (`_agendaStartHour`/`_agendaEndHour`) — `null` hors de cette plage (ex.
/// poste ouvert avant 8 h ou après 19 h), auquel cas aucune ligne n'est
/// dessinée.
double? _currentTimeGridTop() {
  final now = DateTime.now();
  const gridStartMin = _agendaStartHour * 60;
  const gridEndMin = _agendaEndHour * 60;
  final nowMin = now.hour * 60 + now.minute;
  if (nowMin < gridStartMin || nowMin > gridEndMin) return null;
  return (nowMin - gridStartMin) * _agendaPxPerMinute;
}

/// Rang du praticien dans le roster affiché (même ordre que
/// [_practitionerBlockStyle]/légende) — sert à trier les couloirs de
/// [_layoutLanes] pour qu'un même praticien retombe toujours du même côté.
/// Praticien inconnu du roster (ex. #4666 : congé/désactivé) -> relégué en
/// dernier plutôt que planté.
int _practitionerRank(String practitionerId, List<String> practitionerOrder) {
  final index = practitionerOrder.indexOf(practitionerId);
  return index < 0 ? practitionerOrder.length : index;
}

/// Bloc temporel à placer dans un [_DayColumn] : RDV ou pastille de créneau
/// libre, avant répartition en couloirs par [_layoutLanes].
class _LaneItem {
  const _LaneItem({
    required this.top,
    required this.height,
    required this.rawHeight,
    required this.rank,
    required this.order,
    required this.child,
  });

  final double top;
  final double height;

  /// Hauteur réelle avant plancher (#8861) — cf. [_AgendaBlockGeometry.rawHeight].
  final double rawHeight;
  final int rank;
  final int order;
  final Widget child;
}

class _LaidOutLaneItem {
  const _LaidOutLaneItem({
    required this.item,
    required this.columnIndex,
    required this.columns,
  });

  final _LaneItem item;
  final int columnIndex;
  final int columns;
}

/// Répartit [items] en couloirs quand ils se chevauchent dans le temps
/// (#6395/#6393) : un RDV et une pastille de créneau libre de deux
/// praticiens différents à la même heure doivent rester tous les deux
/// lisibles ("occupation croisée", maquette v2 point 3), au lieu du dernier
/// peint qui masquait l'autre en `left:0, right:0`. Les blocs isolés dans le
/// temps gardent la pleine largeur (`columns == 1`). Regroupement par
/// balayage trié sur `top` (les intervalles ne se recoupant pas partitionnent
/// exactement en composantes connexes), puis [_assignLanes] colorie chaque
/// composante par sa concurrence maximale réelle, pas par sa taille (#8968).
///
/// Le chevauchement est jugé sur [_LaneItem.rawHeight] (durée réelle), pas
/// sur `height` (dessin, rehaussé par le plancher #8861) : sinon des RDV
/// courts et disjoints dans le temps se retrouvaient à tort en couloirs
/// (#8870) dès que le plancher faisait recouper leurs rectangles peints.
List<_LaidOutLaneItem> _layoutLanes(List<_LaneItem> items) {
  if (items.isEmpty) return const [];
  final sorted = [...items]..sort((a, b) {
      final byTop = a.top.compareTo(b.top);
      return byTop != 0 ? byTop : a.order.compareTo(b.order);
    });

  final result = <_LaidOutLaneItem>[];
  var clusterStart = 0;
  var clusterEnd = sorted.first.top + sorted.first.rawHeight;
  for (var i = 1; i <= sorted.length; i++) {
    if (i == sorted.length || sorted[i].top >= clusterEnd) {
      result.addAll(_assignLanes(sorted.sublist(clusterStart, i)));
      if (i < sorted.length) {
        clusterStart = i;
        clusterEnd = sorted[i].top + sorted[i].rawHeight;
      }
    } else {
      final end = sorted[i].top + sorted[i].rawHeight;
      if (end > clusterEnd) clusterEnd = end;
    }
  }
  return result;
}

/// Coloration gloutonne d'un cluster (composante connexe d'intervalles) :
/// le nombre de couloirs est sa concurrence maximale, pas sa taille (#8968).
/// Balayage trié sur `top` (tri stable garantissant le nombre minimal de
/// couloirs — théorème classique de coloration d'un graphe d'intervalles),
/// [_practitionerRank] ne départageant que les ex-aequo au même top pour un
/// couloir stable par praticien. Chaque bloc prend le premier couloir libéré
/// (dont le dernier bloc se termine avant son propre début), sinon un
/// nouveau couloir est ouvert.
List<_LaidOutLaneItem> _assignLanes(List<_LaneItem> cluster) {
  final ordered = [...cluster]..sort((a, b) {
      final byTop = a.top.compareTo(b.top);
      if (byTop != 0) return byTop;
      final byRank = a.rank.compareTo(b.rank);
      return byRank != 0 ? byRank : a.order.compareTo(b.order);
    });
  final laneEnds = <double>[];
  final columnIndexByItem = <int>[];
  for (final item in ordered) {
    final freeLane = laneEnds.indexWhere((end) => end <= item.top);
    if (freeLane == -1) {
      columnIndexByItem.add(laneEnds.length);
      laneEnds.add(item.top + item.rawHeight);
    } else {
      columnIndexByItem.add(freeLane);
      laneEnds[freeLane] = item.top + item.rawHeight;
    }
  }
  final columns = laneEnds.length;
  return [
    for (var i = 0; i < ordered.length; i++)
      _LaidOutLaneItem(
        item: ordered[i],
        columnIndex: columnIndexByItem[i],
        columns: columns,
      ),
  ];
}

/// Bloc RDV positionné (`.ev` de la maquette) — couleur par praticien
/// ([_practitionerBlockStyle]), sauf RDV à confirmer qui prend la teinte
/// `warning` (même code couleur que la pastille de légende
/// `agenda_legend_pending` et le [StatusPill] du volet). Sélectionné =
/// contour foncé (`.ev.sel`), sans changer la couleur de fond.
class _AgendaEntryBlock extends StatelessWidget {
  const _AgendaEntryBlock({
    super.key,
    required this.entry,
    required this.practitionerStyle,
    required this.selected,
    required this.onTap,
  });

  final AgendaEntry entry;
  final _PractitionerBlockStyle practitionerStyle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final style = entry.isPending
        ? _PractitionerBlockStyle(
            background: tokens.warningBg,
            border: tokens.warningFg,
            text: NubiaColors.n900,
          )
        : practitionerStyle;
    final subtitle = [
      if (entry.motif != null && entry.motif!.isNotEmpty) entry.motif!,
      if (entry.isPending) 'à confirmer',
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(7, 3, 5, 3),
            decoration: BoxDecoration(
              color: style.background,
              borderRadius: BorderRadius.circular(6),
              border: Border(left: BorderSide(color: style.border, width: 3)),
            ),
            foregroundDecoration: selected
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: NubiaColors.n900, width: 2),
                  )
                : null,
            // `ClipRect` + `OverflowBox` (#6834) plutôt qu'un `SingleChildScrollView`
            // non défilant : un bloc de 30 min (28 px, cf. `_agendaHourHeight`) est
            // plus bas que nom + motif empilés, et `SingleChildScrollView` interpose
            // un viewport défilant entre l'`InkWell` et les `Text` qui bloque la
            // fusion des labels dans le nœud Semantics du bouton (aucune carte de
            // RDV nommée dans l'arbre d'accessibilité). `OverflowBox` laisse le
            // `Column` se dimensionner librement (évite l'assertion `RenderFlex
            // overflowed`) et `ClipRect` rogne le dépassement — même rognage visuel
            // que le `overflow:hidden` de la maquette (`.ev`), sans créer de
            // frontière Semantics.
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.topLeft,
                minHeight: 0,
                maxHeight: double.infinity,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.patientName ?? 'Patient',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        height: 1.15,
                        color: style.text,
                      ),
                    ),
                    if (subtitle.isNotEmpty)
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.15,
                          color: style.text,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Pastille de créneau libre bookable (`.free` de la maquette, #5077) —
/// bordure pointillée via [_DashedRectBox], clic ouvre le dialogue
/// « Nouveau RDV » avec ce créneau déjà choisi.
class _AgendaFreeSlotPill extends StatelessWidget {
  const _AgendaFreeSlotPill({
    super.key,
    required this.slot,
    required this.onTap,
  });

  final Slot slot;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final start = slot.startsAt.toLocal();
    final label =
        '${start.hour.toString().padLeft(2, '0')}:${start.minute.toString().padLeft(2, '0')}';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: _DashedRectBox(
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.add, size: 13, color: NubiaColors.n400),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: NubiaColors.n400,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DayColumnGridPainter extends CustomPainter {
  const _DayColumnGridPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final halfHourPaint = Paint()
      ..color = NubiaColors.n100
      ..strokeWidth = 1;
    final hourPaint = Paint()
      ..color = NubiaColors.n200
      ..strokeWidth = 1;
    var y = 0.0;
    var halfStep = 0;
    while (y <= size.height + 0.5) {
      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y),
        halfStep.isEven ? hourPaint : halfHourPaint,
      );
      y += _agendaHourHeight / 2;
      halfStep++;
    }
  }

  @override
  bool shouldRepaint(covariant _DayColumnGridPainter oldDelegate) => false;
}

/// Hachure `.pause` de la maquette (#8873) : `repeating-linear-gradient(135deg,
/// var(--n100) 0 5px, transparent 5px 10px)`, encadrée haut/bas par une
/// bordure `--n200` — rendue en diagonales plutôt qu'en gradient CSS, Flutter
/// n'ayant pas d'équivalent direct à un gradient répétitif à 135°.
class _PauseHatchPainter extends CustomPainter {
  const _PauseHatchPainter();

  static const _stripeSpacing = 10.0;
  static const _stripeWidth = 5.0;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height));
    final stripePaint = Paint()
      ..color = NubiaColors.n100
      ..style = PaintingStyle.stroke
      ..strokeWidth = _stripeWidth;
    final span = size.width + size.height;
    for (var x = -size.height; x < span; x += _stripeSpacing) {
      canvas.drawLine(Offset(x, 0), Offset(x + size.height, size.height), stripePaint);
    }
    canvas.restore();
    final borderPaint = Paint()
      ..color = NubiaColors.n200
      ..strokeWidth = 1;
    canvas.drawLine(const Offset(0, 0), Offset(size.width, 0), borderPaint);
    canvas.drawLine(
      Offset(0, size.height - 1),
      Offset(size.width, size.height - 1),
      borderPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _PauseHatchPainter oldDelegate) => false;
}

// ---------------------------------------------------------------------------

/// Skeleton de chargement de l'agenda (barre d'outils + liste de cartes).
class _AgendaSkeleton extends StatelessWidget {
  const _AgendaSkeleton();

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('agenda_loading'),
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: const [
            Expanded(child: NubiaSkeletonLoader(height: 24)),
            SizedBox(width: 12),
            NubiaSkeletonLoader(width: 132, height: 44, borderRadius: 8),
          ],
        ),
        const SizedBox(height: 16),
        const NubiaSkeletonLoader(height: 48, borderRadius: 8),
        const SizedBox(height: 16),
        for (var i = 0; i < 5; i++) ...[
          const NubiaSkeletonLoader(height: 76, borderRadius: 12),
          const SizedBox(height: 12),
        ],
      ],
    );
  }
}
