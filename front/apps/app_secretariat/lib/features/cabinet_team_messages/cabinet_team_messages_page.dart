//! Écran de messagerie interne d'équipe (#4156) — fil unique du cabinet,
//! staff↔staff, distinct de la messagerie patient (cabinet_messaging).

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import 'attach_reference_dialog.dart';
import 'cabinet_team_messages_cubit.dart';
import 'mention_text_parser.dart';
import 'message_grouping.dart';

class CabinetTeamMessagesPage extends StatelessWidget {
  const CabinetTeamMessagesPage({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => CabinetTeamMessagesCubit(
        listMessages: GetIt.instance<ListCabinetTeamMessagesUseCase>(),
        listPinnedMessages:
            GetIt.instance<ListPinnedCabinetTeamMessagesUseCase>(),
        sendMessage: GetIt.instance<SendCabinetTeamMessageUseCase>(),
        pinMessage: GetIt.instance<PinCabinetTeamMessageUseCase>(),
        unpinMessage: GetIt.instance<UnpinCabinetTeamMessageUseCase>(),
        listPractitioners: GetIt.instance<ListCabinetPractitionersUseCase>(),
        getAgenda: GetIt.instance<GetCabinetAgendaUseCase>(),
        listSecretariats: GetIt.instance<ListSecretariatsUseCase>(),
        listSecretariatMembers: GetIt.instance<ListSecretariatMembersUseCase>(),
      ),
      child: const _TeamMessagesScaffold(),
    );
  }
}

/// Porte la requête de recherche du fil (#5132) : pas d'état cubit dédié, le
/// fil est court (cf. docstring cubit) donc un filtrage local suffit et
/// laisse `CabinetTeamMessagesLoaded` inchangé quand la recherche est vide.
class _TeamMessagesScaffold extends StatefulWidget {
  const _TeamMessagesScaffold();

  @override
  State<_TeamMessagesScaffold> createState() => _TeamMessagesScaffoldState();
}

class _TeamMessagesScaffoldState extends State<_TeamMessagesScaffold> {
  String _searchQuery = '';

  void _onSearchChanged(String value) => setState(() => _searchQuery = value);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _TeamMessagesAppBar(onSearchChanged: _onSearchChanged),
      body: _TeamMessagesBody(searchQuery: _searchQuery),
    );
  }
}

class _TeamMessagesAppBar extends StatelessWidget
    implements PreferredSizeWidget {
  const _TeamMessagesAppBar({required this.onSearchChanged});

  final ValueChanged<String> onSearchChanged;

  static const _height = kToolbarHeight + 14;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<CabinetTeamMessagesCubit>().state;
    final practitioners = switch (state) {
      CabinetTeamMessagesLoaded(:final practitioners) => practitioners,
      _ => const <CabinetPractitioner>[],
    };
    final staffCount = switch (state) {
      CabinetTeamMessagesLoaded(:final staffCount) => staffCount,
      _ => 0,
    };
    final isWide = MediaQuery.sizeOf(context).width >= 900;

    return AppBar(
      toolbarHeight: _height,
      title: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Messagerie interne'),
          Text(
            "Fil du cabinet · réservé à l'équipe",
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: NubiaColors.n500),
          ),
        ],
      ),
      actions: [
        if (isWide && (practitioners.isNotEmpty || staffCount > 0))
          _TeamRosterSummary(
            practitioners: practitioners,
            staffCount: staffCount,
          ),
        Padding(
          padding: const EdgeInsets.only(right: 16),
          child: SizedBox(
            width: 230,
            child: NubiaSearchBar(
              key: const Key('team_messages_search'),
              hint: 'Rechercher dans le fil…',
              onChanged: onSearchChanged,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Size get preferredSize => const Size.fromHeight(_height);
}

/// Résumé du roster dans la barre d'app (#7668, note ⑧ maquette) : rangée
/// d'avatars + compteur « N membres », desktop uniquement (même seuil que
/// `_TeamAside`) pour éviter le débordement sur mobile étroit.
class _TeamRosterSummary extends StatelessWidget {
  const _TeamRosterSummary({
    required this.practitioners,
    required this.staffCount,
  });

  final List<CabinetPractitioner> practitioners;

  /// Effectif du staff (#6862) : ajouté au total affiché — la pile
  /// d'avatars reste limitée aux praticiens (seule source nominative), mais
  /// le compteur ne doit pas prétendre que l'équipe se limite à eux.
  final int staffCount;

  @override
  Widget build(BuildContext context) {
    final count = practitioners.length + staffCount;
    return Padding(
      key: const Key('team_messages_roster_summary'),
      padding: const EdgeInsets.only(right: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < practitioners.length && i < 4; i++)
            Padding(
              padding: EdgeInsets.only(left: i == 0 ? 0 : 4),
              child: NubiaAvatar(
                initials: initialsFrom(practitioners[i].displayName),
                radius: 12,
              ),
            ),
          const SizedBox(width: 8),
          Text(
            '$count membre${count > 1 ? 's' : ''}',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: NubiaColors.n500),
          ),
        ],
      ),
    );
  }
}

class _TeamMessagesBody extends StatefulWidget {
  const _TeamMessagesBody({required this.searchQuery});

  final String searchQuery;

  @override
  State<_TeamMessagesBody> createState() => _TeamMessagesBodyState();
}

class _TeamMessagesBodyState extends State<_TeamMessagesBody> {
  final _controller = TextEditingController();

  /// Toggle « Épingler » du composeur (#5130/#8181) : le fil n'a pas de
  /// notion de message sélectionné, seulement du prochain message à
  /// expédier — épingler s'applique donc à l'envoi qui suit, pas à un
  /// message déjà posté.
  ///
  /// `ValueNotifier` plutôt que `setState` (#9130) : un `setState` ici
  /// reconstruit tout le volet de fil, y compris le `_Composer` — sur
  /// Flutter web ce rebuild ré-attache l'hôte d'édition DOM du `TextField`
  /// et laisse l'ancien hôte orphelin dans le DOM, prêt à récupérer les
  /// `keydown` au prochain clic. Un `ValueListenableBuilder` local au
  /// bouton « Épingler » n'affecte que lui et ne touche jamais le
  /// `TextField`.
  final _pinNext = ValueNotifier<bool>(false);

  /// Objet du produit joint au prochain message envoyé (#5131/#8228), même
  /// mécanique que [_pinNext] (#9144) : le composeur n'a pas de notion de
  /// message sélectionné, seulement du prochain message à expédier — et un
  /// `setState` ici provoquerait le même réattachement orphelin du `TextField`
  /// que celui documenté sur [_pinNext] (#9130).
  final _attachedReference = ValueNotifier<CabinetTeamMessageReference?>(null);

  /// Compteur de fermetures du dialogue « Joindre un patient, un devis… »
  /// (#9149) : incrémenté à CHAQUE fermeture, annulation comprise — là où
  /// [_attachedReference] ne notifie que si la référence effectivement
  /// choisie diffère de la précédente. #9145 redemandait le focus du
  /// composeur en écoutant [_attachedReference], donc seulement sur une
  /// sélection réelle ; annuler (Échap) laisse sa valeur inchangée (souvent
  /// déjà `null`), aucune notification ne part et le focus reste perdu.
  final _attachDialogClosed = ValueNotifier<int>(0);

  @override
  void dispose() {
    _controller.dispose();
    _pinNext.dispose();
    _attachedReference.dispose();
    _attachDialogClosed.dispose();
    super.dispose();
  }

  void _togglePinNext() => _pinNext.value = !_pinNext.value;

  Future<void> _pickReference(BuildContext context) async {
    final reference = await showAttachReferenceDialog(context);
    if (!mounted) return;
    _attachDialogClosed.value++;
    if (reference == null) return;
    _attachedReference.value = reference;
  }

  void _removeAttachedReference() => _attachedReference.value = null;

  // #8210 : le composeur se vidait inconditionnellement dès l'appel au
  // cubit, avant toute réponse serveur — sur coupure réseau le texte saisi
  // disparaissait sans aucune trace. On attend l'issue de l'envoi et on ne
  // vide le champ (et le toggle « Épingler ») qu'en cas de succès, comme le
  // fait déjà l'app patient (`messaging_page.dart`).
  Future<void> _send(BuildContext context) async {
    final text = _controller.text.trim();
    if (text.isEmpty || isBareMentionSigil(text)) return;
    final cubit = context.read<CabinetTeamMessagesCubit>();
    await cubit.send(
      text,
      pin: _pinNext.value,
      reference: _attachedReference.value,
    );
    if (!mounted) return;
    final state = cubit.state;
    if (state is CabinetTeamMessagesLoaded && state.sendError == null) {
      _controller.clear();
      _pinNext.value = false;
      _attachedReference.value = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<CabinetTeamMessagesCubit, CabinetTeamMessagesState>(
      listenWhen: (_, curr) =>
          curr is CabinetTeamMessagesLoaded && curr.sendError != null,
      listener: (context, state) {
        if (state is CabinetTeamMessagesLoaded && state.sendError != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.sendError!)),
          );
        }
      },
      builder: (context, state) {
        final pinnedMessages = state is CabinetTeamMessagesLoaded
            ? state.pinnedMessages
            : const <CabinetTeamMessage>[];
        final practitioners = state is CabinetTeamMessagesLoaded
            ? state.practitioners
            : const <CabinetPractitioner>[];
        final practitionersInConsultation = state is CabinetTeamMessagesLoaded
            ? state.practitionersInConsultation
            : const <String>{};
        final staffCount =
            state is CabinetTeamMessagesLoaded ? state.staffCount : 0;
        final loadedMessages = state is CabinetTeamMessagesLoaded
            ? state.messages
            : const <CabinetTeamMessage>[];
        final thread = Column(
          children: [
            Expanded(
              child: switch (state) {
                CabinetTeamMessagesLoading() =>
                  const _MessagesSkeleton(key: Key('team_messages_loading')),
                CabinetTeamMessagesError(:final message) => NubiaErrorWidget(
                    key: const Key('team_messages_error'),
                    message: message,
                    onRetry: () =>
                        context.read<CabinetTeamMessagesCubit>().load(),
                  ),
                CabinetTeamMessagesLoaded(:final messages) => _MessagesList(
                    messages: _filterMessages(messages, widget.searchQuery),
                    isSearching: widget.searchQuery.trim().isNotEmpty,
                  ),
              },
            ),
            _Composer(
              controller: _controller,
              enabled: state is CabinetTeamMessagesLoaded && !state.sending,
              onSend: () => _send(context),
              pinNextListenable: _pinNext,
              onTogglePin: _togglePinNext,
              attachedReferenceListenable: _attachedReference,
              attachDialogClosedListenable: _attachDialogClosed,
              onAttachReference: () => _pickReference(context),
              onRemoveAttachedReference: _removeAttachedReference,
            ),
          ],
        );
        return LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth < 900) return thread;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: thread),
                _TeamAside(
                  pinnedMessages: pinnedMessages,
                  teamMembers: _teamMembersFrom(
                    practitioners,
                    practitionersInConsultation,
                  ),
                  staffCount: staffCount,
                  citedReferences: _citedReferencesToday(loadedMessages),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

/// Membre du panneau « Équipe » (#5133) : roster du cabinet, visible en
/// colonne latérale sur desktop. #6245 : plus de données de maquette figées
/// (identités inventées, statut de présence fictif) — construit depuis le
/// vrai roster praticiens (`ListCabinetPractitionersUseCase`, même source
/// que l'agenda, accessible sans restriction admin). #6862 : le staff
/// (secrétariat, assistanat) a bien un équivalent non admin-gated
/// (`GET /cabinet/secretariats/:id/members`, `ProMemberClaims`) mais celui-ci
/// ne porte pas encore les prénoms/noms — son effectif est donc compté
/// (`_TeamStaffSummaryRow`), pas listé nominativement, pour ne pas inventer
/// d'identités.
class _TeamMember {
  const _TeamMember({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.isInConsultation,
  });

  final String id;
  final String name;
  final String subtitle;

  /// Présence dérivée de l'agenda du jour (#7668, note ⑧ maquette) — `true`
  /// si un RDV du praticien est en cours à l'instant du chargement.
  final bool isInConsultation;
}

List<_TeamMember> _teamMembersFrom(
  List<CabinetPractitioner> practitioners,
  Set<String> inConsultationIds,
) =>
    [
      for (final practitioner in practitioners)
        _TeamMember(
          id: practitioner.id,
          name: practitioner.displayName,
          subtitle: practitioner.specialite ?? 'Praticien',
          isInConsultation: inConsultationIds.contains(practitioner.id),
        ),
    ];

/// Ligne du récap « Éléments cités aujourd'hui » (#5131) : objets produit
/// référencés dans le fil du jour. #6245 : dérivé des vraies références
/// portées par [CabinetTeamMessage.reference] (plus de données de maquette).
class _CitedReference {
  const _CitedReference({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;
}

List<_CitedReference> _citedReferencesToday(List<CabinetTeamMessage> messages) {
  final now = DateTime.now();
  final seenTargetIds = <String>{};
  final result = <_CitedReference>[];
  for (final message in messages) {
    final reference = message.reference;
    if (reference == null) continue;
    if (!NubiaDate.isSameDay(message.createdAt, now)) continue;
    if (!seenTargetIds.add(reference.targetId)) continue;
    result.add(_CitedReference(
      icon: _referenceIcon(reference.type),
      title: reference.title,
      subtitle: reference.subtitle,
    ));
  }
  return result;
}

class _TeamAside extends StatelessWidget {
  const _TeamAside({
    required this.pinnedMessages,
    required this.teamMembers,
    required this.staffCount,
    required this.citedReferences,
  });

  final List<CabinetTeamMessage> pinnedMessages;
  final List<_TeamMember> teamMembers;

  /// Effectif du staff (#6862), cf. doc [_TeamMember].
  final int staffCount;
  final List<_CitedReference> citedReferences;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      key: const Key('team_aside'),
      // #8124 : 260px (hérité, jamais revu) affamait le nom du membre — seul
      // identifiant de la ligne (maquette note ⑧) — à toutes les largeurs de
      // fenêtre, l'aside étant à largeur fixe. 296px aligne sur la maquette
      // (`.aside{width:296px}`) et sur le panneau de détail de l'agenda
      // (`agenda_page.dart`, même composant de layout côté secrétariat).
      width: 296,
      padding: const EdgeInsets.all(16),
      decoration: const BoxDecoration(
        border: Border(left: BorderSide(color: NubiaColors.n200)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (pinnedMessages.isNotEmpty) ...[
                    for (final pinned in pinnedMessages) ...[
                      _PinnedNotice(message: pinned),
                      const SizedBox(height: 8),
                    ],
                    const SizedBox(height: 12),
                  ],
                  if (teamMembers.isNotEmpty || staffCount > 0) ...[
                    Row(
                      children: [
                        Icon(Icons.groups,
                            size: 20, color: cs.onSurfaceVariant),
                        const SizedBox(width: 8),
                        Text(
                          'Équipe',
                          style: textTheme.titleMedium
                              ?.copyWith(color: cs.onSurface),
                        ),
                        const SizedBox(width: 8),
                        _TeamCountBadge(
                          count: teamMembers.length + staffCount,
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    for (final member in teamMembers)
                      _TeamMemberRow(member: member),
                    if (staffCount > 0) _TeamStaffSummaryRow(count: staffCount),
                    const SizedBox(height: 20),
                  ],
                  _CitedReferencesRecap(citedReferences: citedReferences),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),
          const _ClinicalDataReminderNote(),
        ],
      ),
    );
  }
}

class _TeamCountBadge extends StatelessWidget {
  const _TeamCountBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('team_aside_count_badge'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: NubiaColors.n100,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        '$count',
        style: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: NubiaColors.n700,
        ),
      ),
    );
  }
}

class _TeamMemberRow extends StatelessWidget {
  const _TeamMemberRow({required this.member});

  final _TeamMember member;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      key: Key('team_member_${member.id}'),
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          NubiaAvatar(initials: initialsFrom(member.name), radius: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  member.name,
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  member.subtitle,
                  style: textTheme.bodySmall?.copyWith(color: NubiaColors.n500),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // #7884 : la pastille a une largeur intrinsèque bornée
          // ("Disponible"/"En consultation") — lui donner un flex (#7858)
          // lui alloue plus de place qu'elle n'en a besoin et affame le nom,
          // seul identifiant de la ligne (maquette note ⑧). Elle garde donc
          // sa largeur naturelle (plafonnée, par sécurité, à la largeur déjà
          // validée en prod par #7858 pour "En consultation"), et c'est
          // l'Expanded du nom qui absorbe le reste de l'espace libre.
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 116),
            child: _PresencePill(isInConsultation: member.isInConsultation),
          ),
        ],
      ),
    );
  }
}

/// Ligne agrégée du staff (secrétariat, assistanat) sous les praticiens
/// nominatifs (#6862) : l'effectif vient de
/// `GET /cabinet/secretariats/:id/members` (accessible sans restriction
/// admin), mais cet endpoint ne porte pas les prénoms/noms — un compte
/// honnête plutôt qu'une liste de noms inventés.
class _TeamStaffSummaryRow extends StatelessWidget {
  const _TeamStaffSummaryRow({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      key: const Key('team_staff_summary'),
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          NubiaAvatar(initials: '+$count', radius: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '$count membre${count > 1 ? 's' : ''} du secrétariat',
              style: textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// Pastille de présence (#7668, note ⑧ maquette) : dérivée de l'agenda du
/// jour, pas d'un statut « absent »/« présent » qu'on ne peut pas vérifier —
/// on ne sait que si un RDV est en cours ou non à l'instant présent.
class _PresencePill extends StatelessWidget {
  const _PresencePill({required this.isInConsultation});

  final bool isInConsultation;

  @override
  Widget build(BuildContext context) {
    return StatusPill(
      label: isInConsultation ? 'En consultation' : 'Disponible',
      variant: isInConsultation
          ? StatusPillVariant.success
          : StatusPillVariant.neutral,
      flexibleLabel: true,
    );
  }
}

/// Mois en clair pour le méta du bloc épinglé (#5130) — même formule que
/// `_formatDayLabel` dans `dashboard/dashboard_content.dart` (pas de
/// dépendance `intl` dans ce package).
const _pinnedNoticeMonths = [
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

String _formatPinnedDate(DateTime d) =>
    '${d.day} ${_pinnedNoticeMonths[d.month - 1]}';

/// Bloc « Épinglé » (#5130) : garde visible en tête de l'aside une consigne
/// durable (fermeture exceptionnelle, changement d'horaire) plutôt que de la
/// laisser se noyer dans le fil. Teinte ambre `warn`, verbatim maquette.
///
/// #9133 : un bloc par message épinglé (plus seulement `pinnedMessages.first`)
/// — clés dérivées de `message.id` pour rester distinctes quand plusieurs
/// épinglages sont affichés simultanément.
class _PinnedNotice extends StatelessWidget {
  const _PinnedNotice({required this.message});

  final CabinetTeamMessage message;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('team_messages_pinned_notice_${message.id}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: NubiaColors.warningBg,
        border: Border.all(color: NubiaColors.warningBorder),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.push_pin, size: 16, color: NubiaColors.warningFg),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'ÉPINGLÉ',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.4,
                    color: NubiaColors.warningFg,
                  ),
                ),
              ),
              Tooltip(
                message: 'Désépingler',
                child: IconButton(
                  key: Key('team_messages_unpin_button_${message.id}'),
                  icon: const Icon(Icons.close,
                      size: 16, color: NubiaColors.warningFg),
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 24, minHeight: 24),
                  onPressed: () => context
                      .read<CabinetTeamMessagesCubit>()
                      .unpin(message.id),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            message.body,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
          ),
          const SizedBox(height: 4),
          Text(
            'Par ${message.senderName} · ${_formatPinnedDate(message.createdAt)}',
            style: const TextStyle(fontSize: 11, color: NubiaColors.n500),
          ),
        ],
      ),
    );
  }
}

/// Récap « Éléments cités aujourd'hui » (#5131) : objets produit référencés
/// dans le fil, en-tête + icône `link` puis une ligne par objet.
class _CitedReferencesRecap extends StatelessWidget {
  const _CitedReferencesRecap({required this.citedReferences});

  final List<_CitedReference> citedReferences;

  @override
  Widget build(BuildContext context) {
    if (citedReferences.isEmpty) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      key: const Key('team_aside_cited_references'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.link, size: 18, color: cs.onSurfaceVariant),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Éléments cités aujourd\'hui',
                style: textTheme.labelLarge?.copyWith(color: cs.onSurface),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (final cited in citedReferences) _CitedReferenceRow(cited: cited),
      ],
    );
  }
}

class _CitedReferenceRow extends StatelessWidget {
  const _CitedReferenceRow({required this.cited});

  final _CitedReference cited;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: NubiaColors.brand50,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(cited.icon, size: 16, color: NubiaColors.brand700),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  cited.title,
                  style: textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: NubiaColors.n700,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  cited.subtitle,
                  style: textTheme.bodySmall?.copyWith(color: NubiaColors.n500),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

List<CabinetTeamMessage> _filterMessages(
  List<CabinetTeamMessage> messages,
  String query,
) {
  final trimmed = query.trim().toLowerCase();
  if (trimmed.isEmpty) return messages;
  return messages
      .where((m) =>
          m.body.toLowerCase().contains(trimmed) ||
          m.senderName.toLowerCase().contains(trimmed))
      .toList();
}

/// Badge rôle de l'auteur (#5125) : teinte violette pour un praticien,
/// neutre pour le staff (secrétaire/assistante) — libellé verbatim maquette.
bool _isPractitionerRole(String role) => role.startsWith('Praticien');

/// Squelette de chargement du fil : esquisse plusieurs lignes de message
/// (auteur/heure + corps), cohérent avec [_MessagesList].
class _MessagesSkeleton extends StatelessWidget {
  const _MessagesSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (var i = 0; i < 6; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: const [
                    NubiaSkeletonLoader(width: 96, height: 12),
                    SizedBox(width: 8),
                    NubiaSkeletonLoader(width: 48, height: 10),
                  ],
                ),
                const SizedBox(height: 6),
                NubiaSkeletonLoader(
                  width: 220 + (i % 3) * 40,
                  height: 14,
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Élément du fil : soit un message, soit un séparateur de jour inséré
/// devant le premier message d'une journée distincte (#5127).
sealed class _ThreadItem {
  const _ThreadItem();
}

class _MessageThreadItem extends _ThreadItem {
  const _MessageThreadItem(this.message, {required this.isContinuation});

  final CabinetTeamMessage message;

  /// #5126 : ce message continue-t-il le groupe du précédent (même auteur,
  /// même jour) ? Décidé par [isMessageContinuation], pas inline ici.
  final bool isContinuation;
}

class _DaySeparatorThreadItem extends _ThreadItem {
  const _DaySeparatorThreadItem(this.day);

  final DateTime day;
}

/// Intercale un [_DaySeparatorThreadItem] devant le premier message de
/// chaque journée distincte (comparaison `NubiaDate.isSameDay`, heure
/// locale — #3856). [messages] est en ordre chronologique croissant, comme
/// déjà consommé par [_MessagesList] (même pattern que la messagerie
/// patient, `app_patient/features/messaging/messaging_page.dart`).
List<_ThreadItem> _threadItemsFor(List<CabinetTeamMessage> messages) {
  final items = <_ThreadItem>[];
  DateTime? previousDay;
  CabinetTeamMessage? previousMessage;
  for (final message in messages) {
    if (previousDay == null ||
        !NubiaDate.isSameDay(previousDay, message.createdAt)) {
      items.add(_DaySeparatorThreadItem(message.createdAt));
      previousDay = message.createdAt;
    }
    items.add(_MessageThreadItem(
      message,
      isContinuation: isMessageContinuation(message, previousMessage),
    ));
    previousMessage = message;
  }
  return items;
}

class _MessagesList extends StatefulWidget {
  const _MessagesList({required this.messages, this.isSearching = false});

  final List<CabinetTeamMessage> messages;
  final bool isSearching;

  @override
  State<_MessagesList> createState() => _MessagesListState();
}

/// #7372, #6830 : le fil doit s'ouvrir sur le dernier message, pas sur le plus
/// ancien. L'API sert les messages en ordre chronologique croissant, donc on
/// pousse le `ScrollController` sur `maxScrollExtent` dès le premier rendu
/// (et à chaque nouveau message) plutôt que d'inverser l'ordre affiché.
class _MessagesListState extends State<_MessagesList> {
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollToBottom();
  }

  @override
  void didUpdateWidget(covariant _MessagesList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.messages.length != oldWidget.messages.length) {
      _scrollToBottom();
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom([int attemptsLeft = 10]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final extent = _scrollController.position.maxScrollExtent;
      if (_scrollController.offset != extent) {
        _scrollController.jumpTo(extent);
      }
      // `ListView.builder` est paresseux : tant que le fil n'a pas été
      // construit jusqu'au bout, `maxScrollExtent` n'est qu'une estimation
      // extrapolée des items déjà posés (sous-estimée si des items ont une
      // hauteur très supérieure à la moyenne). On ré-essaie sur plusieurs
      // frames, le temps que la construction rattrape le vrai bas du fil.
      if (attemptsLeft > 0) {
        _scrollToBottom(attemptsLeft - 1);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.messages.isEmpty) {
      return NubiaEmptyState(
        key: const Key('team_messages_empty'),
        icon: widget.isSearching ? Icons.search_off : Icons.forum_outlined,
        title: widget.isSearching ? 'Aucun résultat' : 'Aucun message',
        subtitle: widget.isSearching
            ? 'Essayez un autre terme de recherche.'
            : 'Écrivez le premier message à votre équipe.',
      );
    }
    final items = _threadItemsFor(widget.messages);
    return ListView.builder(
      key: const Key('team_messages_list'),
      controller: _scrollController,
      padding: const EdgeInsets.all(16),
      itemCount: items.length,
      itemBuilder: (context, i) {
        return switch (items[i]) {
          _DaySeparatorThreadItem(:final day) => _DaySeparator(day: day),
          _MessageThreadItem(:final message, :final isContinuation) =>
            _MessageGroupItem(message: message, isContinuation: isContinuation),
        };
      },
    );
  }
}

/// Un message du fil (#5126, spec design verbatim `.grp`/`.grp.cont`) :
/// un groupe (auteur différent du précédent, ou premier message d'un
/// nouveau jour) affiche avatar + nom + heure ; une continuation
/// (même auteur, même jour) n'affiche que le corps, l'avatar restant
/// masqué (`opacity: 0`, pas retiré) pour garder la gouttière alignée sur
/// le nom du groupe.
class _MessageGroupItem extends StatelessWidget {
  const _MessageGroupItem({
    required this.message,
    required this.isContinuation,
  });

  final CabinetTeamMessage message;
  final bool isContinuation;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(top: isContinuation ? 2 : 14, bottom: 12),
      child: Row(
        key: Key('team_message_${message.id}'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Opacity(
            opacity: isContinuation ? 0 : 1,
            child: NubiaAvatar(
              initials: initialsFrom(message.senderName),
              radius: 16,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!isContinuation) ...[
                  Row(
                    children: [
                      Text(
                        message.senderName,
                        style: Theme.of(context)
                            .textTheme
                            .labelMedium
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      if (message.senderRole != null) ...[
                        const SizedBox(width: 6),
                        StatusPill(
                          label: message.senderRole!,
                          variant: _isPractitionerRole(message.senderRole!)
                              ? StatusPillVariant.practitioner
                              : StatusPillVariant.neutral,
                        ),
                      ],
                      const SizedBox(width: 8),
                      Text(
                        NubiaDate.dayMonthTime(message.createdAt),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                ],
                _MessageBody(body: message.body),
                if (message.reference != null)
                  _ReferenceChip(reference: message.reference!),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Séparateur de date du fil (#5127, spec design verbatim `.dsep`) : filet
/// fin `n200` de chaque côté, pastille pilule centrale (`.t`) portant le
/// libellé relatif (`Hier`/`Aujourd'hui`/date pleine) calculé par la
/// foundation date partagée [NubiaDate.daySeparatorLabel], pas par une
/// implémentation locale.
class _DaySeparator extends StatelessWidget {
  const _DaySeparator({required this.day});

  final DateTime day;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          const Expanded(child: Divider(color: NubiaColors.n200, height: 1)),
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            decoration: BoxDecoration(
              color: NubiaColors.n50,
              border: Border.all(color: NubiaColors.n200),
              borderRadius: BorderRadius.circular(99),
            ),
            child: Text(
              NubiaDate.daySeparatorLabel(day),
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: NubiaColors.n500,
              ),
            ),
          ),
          const Expanded(child: Divider(color: NubiaColors.n200, height: 1)),
        ],
      ),
    );
  }
}

/// Rendu riche du corps d'un message (#5129) : met en surbrillance les
/// mentions `@Nom` (pilule émeraude, `.mention` de la maquette) — une
/// mention est une tâche adressée, pas un message d'ambiance. Le parsing
/// est délégué à [parseMentionSegments], pur et testable indépendamment.
class _MessageBody extends StatelessWidget {
  const _MessageBody({required this.body});

  final String body;

  @override
  Widget build(BuildContext context) {
    final baseStyle = DefaultTextStyle.of(context).style;
    return Text.rich(
      TextSpan(
        children: [
          for (final segment in parseMentionSegments(body))
            if (segment.isMention)
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: NubiaColors.brand50,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    segment.text,
                    style: baseStyle.copyWith(
                      color: NubiaColors.brand800,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              )
            else
              TextSpan(text: segment.text, style: baseStyle),
        ],
      ),
    );
  }
}

/// Icône `.ref` associée à un type de référence (#5131, spec design verbatim).
IconData _referenceIcon(CabinetTeamMessageReferenceType type) => switch (type) {
      CabinetTeamMessageReferenceType.patient => Icons.person_outline,
      CabinetTeamMessageReferenceType.devis => Icons.description_outlined,
      CabinetTeamMessageReferenceType.labWorkOrder =>
        Icons.precision_manufacturing,
      CabinetTeamMessageReferenceType.stockRequest => Icons.inventory_2,
      CabinetTeamMessageReferenceType.agendaSlot => Icons.calendar_month,
    };

/// Cible du lien `Ouvrir` d'une référence (#5131) : route existante
/// correspondante quand `app_secretariat` en a une (patient, devis, stock,
/// agenda). Le bon de travail labo n'a pas d'écran dans cette app (seulement
/// dans `app_practicien`) — fallback informatif en attendant.
void _openReference(
  BuildContext context,
  CabinetTeamMessageReference reference,
) {
  switch (reference.type) {
    case CabinetTeamMessageReferenceType.patient:
      context.push('/patients', extra: reference.targetId);
    case CabinetTeamMessageReferenceType.devis:
      context.push('/devis/${reference.targetId}');
    case CabinetTeamMessageReferenceType.stockRequest:
      context.push('/stock');
    case CabinetTeamMessageReferenceType.agendaSlot:
      context.push('/agenda');
    case CabinetTeamMessageReferenceType.labWorkOrder:
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Bon de travail labo : écran à venir')),
      );
  }
}

/// Carte référence inline (`.ref`, #5131) : transforme un message en fil de
/// travail en pointant vers l'objet réel du produit qu'il cite.
class _ReferenceChip extends StatelessWidget {
  const _ReferenceChip({required this.reference});

  final CabinetTeamMessageReference reference;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('team_message_reference_${reference.targetId}'),
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(_referenceIcon(reference.type),
              size: 20, color: NubiaColors.brand700),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  reference.title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                    color: NubiaColors.n700,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  reference.subtitle,
                  style: const TextStyle(fontSize: 12, color: NubiaColors.n500),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          InkWell(
            key: Key('team_message_reference_open_${reference.targetId}'),
            onTap: () => _openReference(context, reference),
            child: const Text(
              'Ouvrir',
              style: TextStyle(
                color: NubiaColors.brand700,
                fontWeight: FontWeight.w600,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Composer extends StatefulWidget {
  const _Composer({
    required this.controller,
    required this.enabled,
    required this.onSend,
    required this.pinNextListenable,
    required this.onTogglePin,
    required this.attachedReferenceListenable,
    required this.attachDialogClosedListenable,
    required this.onAttachReference,
    required this.onRemoveAttachedReference,
  });

  final TextEditingController controller;
  final bool enabled;
  final VoidCallback onSend;

  /// Le prochain message envoyé sera-t-il épinglé (#5130/#8181) ? Porté par
  /// un `ValueListenable` (#9130) plutôt qu'un `bool` simple pour que seul
  /// le bouton « Épingler » se reconstruise à son changement, jamais le
  /// `TextField` du composeur.
  final ValueListenable<bool> pinNextListenable;
  final VoidCallback onTogglePin;

  /// Objet du produit joint au prochain message envoyé (#5131/#8228), même
  /// mécanique que [pinNextListenable] (#9144) : un `setState` de l'État
  /// ancêtre reconstruirait ce `_Composer` et donc son `TextField`, cf.
  /// [_ComposerState._requestComposerFocus].
  final ValueListenable<CabinetTeamMessageReference?>
      attachedReferenceListenable;

  /// Fermetures du dialogue « Joindre un patient, un devis… » (#9149),
  /// annulation comprise — cf. [_handleAttachDialogClosed].
  final ValueListenable<int> attachDialogClosedListenable;
  final VoidCallback onAttachReference;
  final VoidCallback onRemoveAttachedReference;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _composerFocusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleTextChanged);
    widget.attachDialogClosedListenable
        .addListener(_handleAttachDialogClosed);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleTextChanged);
    widget.attachDialogClosedListenable
        .removeListener(_handleAttachDialogClosed);
    _composerFocusNode.dispose();
    super.dispose();
  }

  void _handleTextChanged() => setState(() {});

  @override
  void didUpdateWidget(covariant _Composer oldWidget) {
    super.didUpdateWidget(oldWidget);
    // #9151 : `widget.enabled` repasse à `true` une fois l'envoi précédent
    // résolu (succès ou erreur) — c'est le signal fiable pour relâcher le
    // verrou local posé par `_handleSend`, plutôt qu'un délai arbitraire.
    if (_sendInFlight && !oldWidget.enabled && widget.enabled) {
      setState(() => _sendInFlight = false);
    }
  }

  /// Affordance « Joindre un patient, un devis… » (#5131/#8228, régression
  /// #9144, régression #9149) : contrairement à « Épingler »/« Mentionner »,
  /// le bouton qui déclenche ce changement (`onAttachReference`) ouvre un
  /// dialogue modal et rend la main de façon asynchrone depuis l'État
  /// ancêtre — ce `_Composer` n'a donc aucune occasion de redemander le
  /// focus en retour d'un callback synchrone comme
  /// [_insertMention]/[_handleTogglePin]. #9145 écoutait
  /// [_Composer.attachedReferenceListenable], qui ne notifie que si la
  /// référence effectivement choisie change — annuler le dialogue (Échap)
  /// sans rien choisir ne déclenchait donc jamais la redemande de focus. En
  /// écoutant à la place [_Composer.attachDialogClosedListenable], qui
  /// s'incrémente à CHAQUE fermeture du dialogue (sélection ou annulation),
  /// la fermeture du dialogue (quel que soit l'appelant) redemande toujours
  /// le focus du composeur.
  void _handleAttachDialogClosed() => _requestComposerFocus();

  /// Compteur de générations de demande de focus (#9139) : `_insertMention`
  /// et `_handleTogglePin` redemandent chacun le focus du composeur de façon
  /// asynchrone et indépendante (#6995, #9131/#9135). Enchaînés, leurs deux
  /// séquences se chevauchent et la plus ancienne réattache un hôte
  /// d'édition DOM que la plus récente est en train de remplacer, ce qui
  /// l'orpheline définitivement. En faisant transiter les deux par cette
  /// méthode unique, toute réassertion différée se désiste dès qu'une
  /// demande plus récente a démarré : seule la dernière séquence lancée va
  /// jusqu'au bout, quel que soit l'ordre ou le chevauchement des clics.
  ///
  /// Pas de `requestFocus` immédiat ici (régression #9142) : dès qu'on
  /// l'appelle une première fois, `FocusNode`/`FocusManager` considère ce
  /// nœud comme le focus primaire côté framework. Si le focus DOM réel part
  /// ensuite ailleurs sans passer par ce `FocusNode` (clic natif sur un
  /// bouton, hôte DOM détruit/recréé par un changement de variante), le
  /// framework ne voit aucun changement à réappliquer et un unique appel
  /// différé devient un no-op : le focus reste perdu indéfiniment (#9131/
  /// #9135 corrigeait `_handleTogglePin` justement en n'appelant
  /// `requestFocus` qu'une seule fois, après délai).
  ///
  /// Un délai fixe de deux frames ne suffit pas non plus (régression #9142),
  /// et réitérer un `requestFocus` isolé sur plusieurs frames ne corrige
  /// rien de plus (#9143, mesuré insuffisant par la QA → #9146, 14/24 puis
  /// 12/24 : aucun gain) : dans `FocusManager._markNextFocus`, une demande
  /// de focus sur un nœud déjà `_primaryFocus` est silencieusement
  /// abandonnée **sans même planifier de mise à jour** — dès le 1er appel
  /// réussi, tous les suivants sont des no-op, y compris si le focus DOM
  /// réel est reparti ailleurs sans que le framework ne l'ait vu (hôte DOM
  /// du bouton voisin détruit après coup par le changement de variante).
  ///
  /// [_forceComposerFocusResync] force à la place une vraie transition :
  /// `unfocus()` fait sortir le composeur du focus primaire (notifie
  /// `EditableText`, referme sa connexion d'entrée), puis `requestFocus()`
  /// une frame plus tard l'y fait réellement rentrer et rouvre la connexion
  /// côté plateforme — ce qu'un `requestFocus` répété seul ne déclenche
  /// jamais une fois le nœud considéré focus. Elle n'est jouée qu'une
  /// fois, et seulement après un tampon de 3 frames suivant la 1re demande
  /// (donc ≥5 frames après le clic) : assez tard pour ne jamais interférer
  /// avec le cas courant, déjà résolu par cette 1re demande (ni avec une
  /// frappe immédiate, cf. le test associé à #9122), mais sans attendre une
  /// action de l'utilisateur pour rattraper le focus DOM volé par la
  /// recréation du bouton.
  int _focusRequestGeneration = 0;

  static const _focusResyncBufferFrames = 3;

  void _requestComposerFocus() {
    final generation = ++_focusRequestGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _focusRequestGeneration) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || generation != _focusRequestGeneration) return;
        _composerFocusNode.requestFocus();
        _forceComposerFocusResync(generation, _focusResyncBufferFrames);
      });
    });
  }

  void _forceComposerFocusResync(int generation, int remainingBufferFrames) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _focusRequestGeneration) return;
      if (remainingBufferFrames > 0) {
        _forceComposerFocusResync(generation, remainingBufferFrames - 1);
        return;
      }
      _composerFocusNode.unfocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || generation != _focusRequestGeneration) return;
        _composerFocusNode.requestFocus();
      });
    });
  }

  // #6923 : le refus d'un message vide (ou `@` seul) est muet côté
  // `_send` — le bouton doit donc être désactivé dans ces cas, comme
  // « Créer le dossier » sur /patients/new, plutôt que de laisser un clic
  // actif ne produire aucun retour.
  //
  // #9151 : `_sendInFlight` est posé *synchroniquement* dans `_handleSend`,
  // avant même l'appel à `widget.onSend()` — contrairement à
  // `widget.enabled`, qui ne retombe à `false` qu'après un aller-retour par
  // le cubit (`emit` → rebuild du `BlocConsumer` → rebuild de ce
  // `_Composer`), soit une à deux frames plus tard. Un double ⏎ sans délai
  // passait donc ce délai de propagation et rejouait l'envoi.
  bool _sendInFlight = false;

  bool get _canSend {
    if (!widget.enabled || _sendInFlight) return false;
    final text = widget.controller.text.trim();
    return text.isNotEmpty && !isBareMentionSigil(text);
  }

  void _handleSend() {
    if (!_canSend) return;
    setState(() => _sendInFlight = true);
    widget.onSend();
  }

  // ⇧⏎ insère un saut de ligne sans envoyer, ⏎ seul envoie (#4538 conservé).
  // Géré manuellement : le clavier physique ne distingue pas les deux dans
  // un champ multiligne sans interception explicite.
  void _insertNewline() {
    final controller = widget.controller;
    final selection = controller.selection;
    final text = controller.text;
    final start = selection.start < 0 ? text.length : selection.start;
    final end = selection.end < 0 ? text.length : selection.end;
    controller.value = TextEditingValue(
      text: text.replaceRange(start, end, '\n'),
      selection: TextSelection.collapsed(offset: start + 1),
    );
  }

  /// Affordance « Mentionner » (#5129) : insère `@` à la position du
  /// curseur pour amorcer une mention `@Nom`, mise en avant par
  /// [_MessageBody] une fois le message envoyé. Rend la main au composeur
  /// (#6995, #9139) via [_requestComposerFocus] : sans ça, le focus reste
  /// sur le bouton et la frappe qui suit est perdue.
  void _insertMention() {
    final controller = widget.controller;
    final selection = controller.selection;
    final text = controller.text;
    final start = selection.start < 0 ? text.length : selection.start;
    final end = selection.end < 0 ? text.length : selection.end;
    controller.value = TextEditingValue(
      text: text.replaceRange(start, end, '@'),
      selection: TextSelection.collapsed(offset: start + 1),
    );
    _requestComposerFocus();
  }

  /// Affordance « Épingler » (#8863, correction #8874, correction #9122,
  /// #9130, régression #9131, #9139) : `onTogglePin` ne porte plus de
  /// `setState` de l'État ancêtre — il écrit dans un `ValueNotifier` écouté
  /// localement par le bouton (`pinNextListenable`), donc ni le volet de fil
  /// ni le `_Composer` ne se reconstruisent ici. Mais, contrairement à
  /// `_insertMention`, le bouton LUI-MÊME change de variante (secondaire →
  /// primaire), donc de type de widget (`OutlinedButton` → `FilledButton`) :
  /// son hôte DOM est détruit et recréé à la frame suivante, ce qui lui
  /// permet de voler le focus qu'on vient de poser sur le composeur si
  /// `requestFocus` est appelé avant que cette frame n'ait eu lieu (#9131).
  /// Comme pour la reconstruction de tout le volet (#8874 → #9122), il faut
  /// laisser passer une frame entière de plus que la seule reconstruction du
  /// bouton avant de redemander le focus — géré par [_requestComposerFocus].
  void _handleTogglePin() {
    widget.onTogglePin();
    _requestComposerFocus();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.enter) {
      return KeyEventResult.ignored;
    }
    if (!widget.enabled) return KeyEventResult.ignored;
    if (HardwareKeyboard.instance.isShiftPressed) {
      _insertNewline();
    } else {
      _handleSend();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              // Scroll horizontal : sur un composeur étroit (mobile), le
              // libellé complet du bouton ne tient pas dans la largeur
              // disponible — NubiaButton ne wrappe pas son label.
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    // #8228 : l'endpoint existe désormais (#8221,
                    // `POST .../messages` accepte `reference`) — le bouton
                    // ouvre le dialogue de recherche d'objet plutôt que de
                    // rester grisé avec un motif qui ne tenait plus.
                    NubiaButton(
                      key: const Key('team_message_attach_reference_button'),
                      label: 'Joindre un patient, un devis…',
                      icon: Icons.link,
                      variant: NubiaButtonVariant.secondary,
                      size: NubiaButtonSize.sm,
                      onPressed:
                          widget.enabled ? widget.onAttachReference : null,
                    ),
                    const SizedBox(width: 8),
                    ValueListenableBuilder<bool>(
                      valueListenable: widget.pinNextListenable,
                      builder: (context, pinNext, _) => Tooltip(
                        message: pinNext
                            ? 'Le prochain message envoyé sera épinglé.'
                            : 'Épingler le prochain message envoyé.',
                        child: NubiaButton(
                          key: const Key('team_message_pin_button'),
                          label: 'Épingler',
                          icon: Icons.push_pin,
                          variant: pinNext
                              ? NubiaButtonVariant.primary
                              : NubiaButtonVariant.secondary,
                          size: NubiaButtonSize.sm,
                          onPressed: widget.enabled ? _handleTogglePin : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    NubiaButton(
                      key: const Key('team_message_mention_button'),
                      label: 'Mentionner',
                      icon: Icons.alternate_email,
                      variant: NubiaButtonVariant.secondary,
                      size: NubiaButtonSize.sm,
                      onPressed: widget.enabled ? _insertMention : null,
                    ),
                  ],
                ),
              ),
            ),
            ValueListenableBuilder<CabinetTeamMessageReference?>(
              valueListenable: widget.attachedReferenceListenable,
              builder: (context, attachedReference, _) {
                if (attachedReference == null) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: NubiaChip(
                    key: const Key('team_message_attached_reference_chip'),
                    label: attachedReference.title,
                    icon: _referenceIcon(attachedReference.type),
                    variant: NubiaChipVariant.input,
                    onRemove: widget.onRemoveAttachedReference,
                  ),
                );
              },
            ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Focus(
                    onKeyEvent: _handleKey,
                    child: NubiaTextField(
                      key: const Key('team_message_input'),
                      variant: NubiaTextFieldVariant.multiline,
                      controller: widget.controller,
                      focusNode: _composerFocusNode,
                      enabled: widget.enabled,
                      hint: 'Écrire à l\'équipe…',
                      onChanged: (_) {},
                      // #4538 : Entrée envoie (réflexe universel dans un chat).
                      onSubmitted: _canSend ? (_) => _handleSend() : null,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  key: const Key('team_message_send_button'),
                  tooltip: 'Envoyer',
                  onPressed: _canSend ? _handleSend : null,
                  icon: const Icon(Icons.send_outlined),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Row(
              key: Key('team_message_keyboard_hints'),
              children: [
                _KeyHint(shortcut: '⏎', label: 'envoyer'),
                SizedBox(width: 8),
                _KeyHint(shortcut: '⇧⏎', label: 'nouvelle ligne'),
              ],
            ),
            const SizedBox(height: 6),
            const _NoClinicalDataHint(),
          ],
        ),
      ),
    );
  }
}

/// Encart note (#5135) : le fil du cabinet est distinct de la messagerie
/// patient, les échanges cliniques restent dans le dossier médical.
class _ClinicalDataReminderNote extends StatelessWidget {
  const _ClinicalDataReminderNote();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('team_messages_aside_note'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: NubiaColors.n50,
        border: Border.all(color: NubiaColors.n200),
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield, size: 16, color: NubiaColors.n500),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              'Ce fil est interne au cabinet et distinct de la messagerie '
              'patient. Les échanges cliniques doivent rester dans le '
              'dossier médical.',
              style: TextStyle(fontSize: 11.5, color: NubiaColors.n600),
            ),
          ),
        ],
      ),
    );
  }
}

/// Rappel sous le composeur (#5135) : ce fil est interne au cabinet, pas de
/// données cliniques (#4156).
class _NoClinicalDataHint extends StatelessWidget {
  const _NoClinicalDataHint();

  @override
  Widget build(BuildContext context) {
    return const Row(
      key: Key('team_message_no_clinical_data_hint'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.shield, size: 14, color: NubiaColors.n500),
        SizedBox(width: 4),
        // Flexible : sur mobile étroit (400 px, cf. le test #5133 du panneau
        // « Équipe ») le libellé dépasse la largeur du composeur et fait
        // déborder la Row. Flexible le laisse se replier au lieu de rogner.
        Flexible(
          child: Text(
            'Aucune donnée clinique dans ce fil',
            style: TextStyle(fontSize: 11.5, color: NubiaColors.n500),
          ),
        ),
      ],
    );
  }
}

/// Rappel clavier sous le composeur : pastille de raccourci + libellé.
class _KeyHint extends StatelessWidget {
  const _KeyHint({required this.shortcut, required this.label});

  final String shortcut;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: NubiaColors.n50,
            border: Border.all(color: NubiaColors.n200),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            shortcut,
            style: const TextStyle(fontSize: 10, color: NubiaColors.n600),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: const TextStyle(fontSize: 10, color: NubiaColors.n600),
        ),
      ],
    );
  }
}
