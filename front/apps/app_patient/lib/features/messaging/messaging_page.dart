import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/app_router.dart';
import '../../router/back_or_home_leading.dart';
import 'messaging_bloc.dart';
import 'messaging_event.dart';
import 'messaging_state.dart';

/// Numéro du cabinet affiché dans la mention d'urgence sous le composeur
/// (#5284). [Conversation] n'expose aujourd'hui aucun numéro de téléphone
/// cabinet — constante à remplacer par une valeur issue du contrat
/// conversation/cabinet dès qu'un tel champ existera côté back.
const _kEmergencyCabinetPhone = '01 42 61 08 90';

/// Onglet "Messages" — liste des conversations + thread + envoi.
///
/// Consomme le [MessagingBloc] fourni par le parent (DashboardPage).
class MessagingPage extends StatelessWidget {
  const MessagingPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const _MessagingBody();
  }
}

// ---------------------------------------------------------------------------

/// En-tête de l'écran Messages : titre + compteur de synthèse
/// « N conversations · M non lus » sous le titre, verbatim maquette
/// design-v2 (point 1) — même pattern que `NotificationsAppBar`.
///
/// Doit être placée dans un [BlocProvider<MessagingBloc>].
class MessagingAppBar extends StatelessWidget implements PreferredSizeWidget {
  const MessagingAppBar({super.key});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<MessagingBloc, MessagingState>(
      builder: (context, state) {
        final conversations =
            state is MessagingConversationsLoaded ? state.conversations : null;
        return AppBar(
          // #7419 : route de premier niveau atteignable par lien direct
          // (notification push, `NotificationRouteResolver`) — sans pile de
          // navigation à dépiler, l'écran n'offrait aucune sortie (même
          // pattern que `documents`/`prescriptions`/`oubliettes`, #6457).
          leading: backOrHomeLeading(context),
          titleSpacing: 0,
          title: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Messages',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                overflow: TextOverflow.ellipsis,
              ),
              if (conversations != null && conversations.isNotEmpty)
                Text(
                  _summaryLabel(conversations),
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: NubiaColors.n500,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
        );
      },
    );
  }

  static String _summaryLabel(List<Conversation> conversations) {
    final unread =
        conversations.fold<int>(0, (sum, conv) => sum + conv.unreadCount);
    final convWord = pluralize(conversations.length, 'conversation');
    final unreadWord = pluralize(unread, 'non lu');
    return '${conversations.length} $convWord · $unread $unreadWord';
  }
}

// ---------------------------------------------------------------------------

class _MessagingBody extends StatelessWidget {
  const _MessagingBody();

  @override
  Widget build(BuildContext context) {
    return BlocListener<MessagingBloc, MessagingState>(
      listenWhen: (previous, current) =>
          current is MessagingThreadLoaded && current.sendError != null,
      listener: (context, state) {
        final message = (state as MessagingThreadLoaded).sendError!;
        NubiaSnackbar.show(
          context: context,
          message: message,
          variant: NubiaSnackbarVariant.error,
        );
        context.read<MessagingBloc>().add(const MessagingSendErrorDismissed());
      },
      child: BlocBuilder<MessagingBloc, MessagingState>(
        builder: (context, state) {
          if (state is MessagingInitial ||
              state is MessagingConversationsLoading) {
            return const Center(
              key: Key('messaging_loading'),
              child: CircularProgressIndicator(),
            );
          }
          if (state is MessagingConversationsError) {
            return NubiaErrorWidget(
              key: const Key('messaging_error'),
              message: state.message,
              onRetry: () => context
                  .read<MessagingBloc>()
                  .add(const MessagingConversationsLoadRequested()),
            );
          }
          if (state is MessagingConversationsLoaded) {
            if (state.conversations.isEmpty) {
              return const NubiaEmptyState(
                key: Key('messaging_empty'),
                icon: Icons.chat_bubble_outline,
                title: 'Aucun message',
                subtitle: 'Votre cabinet vous contactera ici.',
              );
            }
            return _ConversationsList(conversations: state.conversations);
          }
          if (state is MessagingThreadLoading) {
            return const Center(
              key: Key('messaging_thread_loading'),
              child: CircularProgressIndicator(),
            );
          }
          if (state is MessagingThreadLoaded) {
            return _ThreadView(state: state);
          }
          if (state is MessagingThreadError) {
            return NubiaErrorWidget(
              key: const Key('messaging_thread_error'),
              message: state.message,
              onRetry: () => context
                  .read<MessagingBloc>()
                  .add(MessagingThreadRequested(state.conversationId)),
            );
          }
          return const SizedBox.shrink();
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _ConversationsList extends StatelessWidget {
  const _ConversationsList({required this.conversations});

  final List<Conversation> conversations;

  @override
  Widget build(BuildContext context) {
    final items = _listItemsFor(conversations);
    return ListView.builder(
      key: const Key('messaging_conversations_list'),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return switch (item) {
          _PreviousConversationsHeader() => const _PreviousSectionLabel(),
          _ConversationRow(:final conversation) =>
            _buildRow(context, conversation),
        };
      },
    );
  }

  ListRow _buildRow(BuildContext context, Conversation conv) {
    final last = conv.lastMessage;
    // Le contrat liste (`GET /v1/conversations`) renvoie
    // `last_message_at` + `last_message_preview` (aperçu tronqué côté
    // serveur) ; fallback sur l'état non-lu pour les anciens payloads.
    final lastAt = conv.lastMessageAt ?? last?.sentAt;
    return ListRow(
      key: Key('conv_${conv.id}'),
      leading: _InterlocutorAvatar(type: conv.interlocutorType),
      title: conv.cabinetName,
      subtitleWidget: _ConversationSubtitle(
        who: _who(conv),
        preview: _subtitle(conv.lastMessagePreview ?? last?.text, conv.unreadCount),
        unread: conv.unreadCount > 0,
      ),
      unread: conv.unreadCount > 0,
      trailing: _Trailing(
        timestamp: lastAt != null ? NubiaDate.relative(lastAt) : null,
        urgent: last?.urgency == MessageUrgency.urgent,
      ),
      onTap: () => context.go(
        '${AppRouter.messaging}/${conv.id}',
        extra: conv,
      ),
    );
  }

  /// Sous-titre affiché sous le nom du cabinet : aperçu du dernier message
  /// (`last_message_preview`) ; à défaut on résume l'état non-lu.
  static String _subtitle(String? preview, int unreadCount) {
    if (preview != null && preview.trim().isNotEmpty) return preview.trim();
    if (unreadCount > 0) {
      return unreadCount == 1
          ? '1 nouveau message'
          : '$unreadCount nouveaux messages';
    }
    return 'Appuyez pour ouvrir la conversation';
  }

  /// Sous-ligne auteur/rôle sous le nom de l'interlocuteur (maquette
  /// design-v2, point 3) : le patient échange soit avec une personne nommée
  /// du cabinet (`last_message_author_name`/`last_message_author_role`, #7421
  /// — le contrat liste ne renvoie pas d'objet `last_message`), soit avec la
  /// pharmacie — dont les envois ne sont jamais signés par une personne.
  static String? _who(Conversation conv) {
    if (conv.interlocutorType == ConversationInterlocutorType.pharmacy) {
      return 'Votre pharmacie';
    }
    return conv.lastMessageAuthorName ?? conv.lastMessageAuthorRole;
  }
}

/// Élément affiché dans la liste des conversations : soit une ligne de
/// conversation, soit le séparateur de section devant les fils déjà lus
/// (maquette design-v2, point 2 — « Conversations précédentes »).
sealed class _ConversationListItem {
  const _ConversationListItem();
}

class _ConversationRow extends _ConversationListItem {
  const _ConversationRow(this.conversation);

  final Conversation conversation;
}

class _PreviousConversationsHeader extends _ConversationListItem {
  const _PreviousConversationsHeader();
}

/// Regroupe les conversations non lues en tête (sans en-tête, comme les
/// fils "récents" de la maquette), puis insère un séparateur de section
/// devant le reste — dès lors qu'il y a effectivement deux groupes à
/// distinguer.
List<_ConversationListItem> _listItemsFor(List<Conversation> conversations) {
  final unread = conversations.where((conv) => conv.unreadCount > 0);
  final previous = conversations.where((conv) => conv.unreadCount == 0);
  return [
    for (final conv in unread) _ConversationRow(conv),
    if (unread.isNotEmpty && previous.isNotEmpty)
      const _PreviousConversationsHeader(),
    for (final conv in previous) _ConversationRow(conv),
  ];
}

/// Libellé du séparateur de section (maquette design-v2, point 2) :
/// capitales grises, verbatim `.gh` de la maquette — même pattern que
/// `_DocumentGroupHeader` (`documents_page.dart`).
class _PreviousSectionLabel extends StatelessWidget {
  const _PreviousSectionLabel();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Text(
        'CONVERSATIONS PRÉCÉDENTES',
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.5,
          color: NubiaColors.n400,
        ),
      ),
    );
  }
}

/// Sous-titre à deux lignes d'une ligne de conversation : auteur/rôle
/// (maquette design-v2, point 3) au-dessus de l'aperçu du dernier message.
/// `ListRow.subtitle` ne porte qu'une seule ligne de texte, d'où ce widget
/// libre passé en `subtitleWidget`.
class _ConversationSubtitle extends StatelessWidget {
  const _ConversationSubtitle({
    required this.who,
    required this.preview,
    required this.unread,
  });

  final String? who;
  final String preview;
  final bool unread;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (who != null)
          Text(
            who!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
          ),
        Text(
          preview,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodySmall?.copyWith(
            color: unread ? cs.onSurfaceVariant : tokens.textTertiary,
            fontWeight: unread ? FontWeight.w500 : FontWeight.w400,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Teinte bleue de la pharmacie, hors palette [NubiaColors] (verbatim
/// maquette design-v2, point 9 — même paire que la pastille pharmacie de
/// `notifications_page.dart`).
class _PharmacyColors {
  static const bg = Color(0xFFE0F2FE);
  static const fg = Color(0xFF0369A1);
}

/// Avatar carré arrondi de la liste des conversations (#5285) : pictogramme
/// et teinte distincts selon le type d'interlocuteur (cabinet vs pharmacie),
/// pour éviter la confusion entre les deux messageries (`pharma_messaging`
/// a son propre back-end).
class _InterlocutorAvatar extends StatelessWidget {
  const _InterlocutorAvatar({required this.type});

  final ConversationInterlocutorType type;

  @override
  Widget build(BuildContext context) {
    final isPharmacy = type == ConversationInterlocutorType.pharmacy;
    final background = isPharmacy ? _PharmacyColors.bg : NubiaColors.brand100;
    final foreground = isPharmacy ? _PharmacyColors.fg : NubiaColors.brand800;
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(
        isPharmacy ? Icons.local_pharmacy : Icons.medical_services,
        color: foreground,
        size: 20,
      ),
    );
  }
}

class _Trailing extends StatelessWidget {
  const _Trailing({required this.timestamp, required this.urgent});

  final String? timestamp;
  final bool urgent;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (timestamp != null)
          Text(
            timestamp!,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: tokens.textTertiary,
                ),
          ),
        if (urgent) ...[
          const SizedBox(height: 4),
          const NubiaBadge.label(
            label: 'Urgent',
            variant: NubiaBadgeVariant.error,
          ),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------

class _ThreadView extends StatefulWidget {
  const _ThreadView({required this.state});

  final MessagingThreadLoaded state;

  @override
  State<_ThreadView> createState() => _ThreadViewState();
}

class _ThreadViewState extends State<_ThreadView> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _send() {
    final text = _controller.text.trim();
    if (text.isEmpty) return;
    context.read<MessagingBloc>().add(MessagingSendRequested(
          conversationId: widget.state.conversation.id,
          text: text,
        ));
    // #6885 : ne pas vider ici — sur échec (coupure réseau, etc.) le champ
    // se viderait comme en cas de succès, sans trace du texte perdu. On ne
    // vide le composeur qu'à la confirmation du succès, cf. `BlocListener`
    // ci-dessous.
  }

  /// Réponse rapide (#5283) : pré-remplit puis envoie directement, sans
  /// passer par le clavier — la majorité des réponses patient tiennent en
  /// trois mots.
  void _sendQuickReply(String text) {
    _controller.text = text;
    _send();
  }

  /// Puces de réponse rapide (#9005) : aiguillées sur `interlocutorType`,
  /// comme déjà fait pour l'avatar et le sous-titre de la liste
  /// (`_InterlocutorAvatar`, `_who`). Une officine ne prend pas de
  /// rendez-vous — « Proposer un créneau » n'a de sens que pour le cabinet ;
  /// le jeu pharmacie reprend le cadrage de sa propre maquette
  /// (`Pharmacie Messagerie v2.html`, point 6) : disponibilité et horaires.
  List<_QuickReply> _quickRepliesFor(ConversationInterlocutorType type) {
    if (type == ConversationInterlocutorType.pharmacy) {
      return const [
        _QuickReply(
          key: Key('messaging_quick_reply_order_ready'),
          label: 'Ma commande est-elle prête ?',
          icon: Icons.inventory_2,
        ),
        _QuickReply(
          key: Key('messaging_quick_reply_hours'),
          label: 'Quels sont vos horaires ?',
          icon: Icons.schedule,
        ),
        _QuickReply(
          key: Key('messaging_quick_reply_thanks'),
          label: 'Merci !',
          icon: Icons.check,
        ),
      ];
    }
    return const [
      _QuickReply(
        key: Key('messaging_quick_reply_slot'),
        label: 'Proposer un créneau',
        icon: Icons.event_available,
      ),
      _QuickReply(
        key: Key('messaging_quick_reply_thanks'),
        label: 'Merci !',
        icon: Icons.check,
      ),
      _QuickReply(
        key: Key('messaging_quick_reply_callback'),
        label: 'Je rappelle',
        icon: Icons.schedule,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return BlocListener<MessagingBloc, MessagingState>(
      // #6885 : sur coupure réseau pendant l'envoi, le champ se vidait
      // immédiatement (signal visuel de succès) sans que le message ne
      // soit jamais parti. On ne vide le composeur qu'à la confirmation du
      // succès (transition sending:true -> false sans sendError) ; en cas
      // d'échec le texte reste dans le champ pour permettre de réessayer.
      listenWhen: (previous, current) =>
          previous is MessagingThreadLoaded &&
          previous.sending &&
          current is MessagingThreadLoaded &&
          !current.sending,
      listener: (context, current) {
        if ((current as MessagingThreadLoaded).sendError == null) {
          _controller.clear();
        }
      },
      child: Column(
        children: [
          // Thread header with back button
          Material(
            elevation: 1,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Row(
                children: [
                  IconButton(
                    key: const Key('messaging_back_button'),
                    icon: const Icon(Icons.arrow_back),
                    tooltip: 'Retour',
                    // Fil atteignable par URL directe (deep link, F5) : sur
                    // `/messaging/:id` seul, la pile est vide et `pop()`
                    // inconditionnel lève `GoError: There is nothing to pop`
                    // sans aucune sortie de secours (#7075).
                    onPressed: () => context.canPop()
                        ? context.pop()
                        : context.go(AppRouter.messaging),
                  ),
                  Expanded(
                    child: Text(
                      state.conversation.cabinetName.isNotEmpty
                          ? state.conversation.cabinetName
                          : 'Conversation',
                      style: Theme.of(context).textTheme.titleMedium,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
          // Messages list — #4545 : `reverse: true` + index inversé plutôt
          // qu'un ScrollController piloté manuellement. La conversation
          // s'ouvre ainsi directement sur le dernier message (au lieu du
          // tout premier, historique), et reste ancrée en bas à chaque
          // nouveau message (envoyé ou reçu) sans code de scroll dédié — même
          // mécanisme que les listes de chat usuelles (WhatsApp, Slack…).
          Expanded(
            child: state.messages.isEmpty
                ? const Center(
                    key: Key('messaging_thread_empty'),
                    child: Text('Aucun message dans cette conversation.'),
                  )
                : Builder(
                    builder: (context) {
                      final items = _threadItemsFor(state.messages);
                      return ListView.builder(
                        key: const Key('messaging_thread_messages'),
                        reverse: true,
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        itemCount: items.length,
                        itemBuilder: (context, i) {
                          final item = items[items.length - 1 - i];
                          return switch (item) {
                            _DaySeparator() => _DaySeparatorLabel(day: item.day),
                            _MessageItem() => _MessageBubble(message: item.message),
                          };
                        },
                      );
                    },
                  ),
          ),
          // Input bar
          const Divider(height: 1),
          // Réponses rapides (#5283, aiguillées par interlocuteur — #9005) :
          // trois suggestions contextuelles au-dessus du composeur, pour
          // répondre sans ouvrir le clavier.
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                key: const Key('messaging_quick_replies'),
                children: [
                  for (final reply
                      in _quickRepliesFor(state.conversation.interlocutorType))
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      // Action one-shot (envoi immédiat), pas une bascule : on
                      // fixe le rôle accessible à "bouton" plutôt que
                      // d'hériter du rôle "switch" de NubiaChipVariant.filter.
                      child: Semantics(
                        button: true,
                        child: NubiaChip(
                          key: reply.key,
                          label: reply.label,
                          icon: reply.icon,
                          variant: NubiaChipVariant.choice,
                          onTap: state.sending
                              ? null
                              : () => _sendQuickReply(reply.label),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: NubiaTextField(
                    key: const Key('messaging_input'),
                    controller: _controller,
                    hint: 'Votre message…',
                    borderRadius: 21,
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 8),
                state.sending
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : NubiaButton.icon(
                        key: const Key('messaging_send_button'),
                        icon: Icons.send,
                        onPressed: _send,
                        semanticLabel: 'Envoyer le message',
                      ),
              ],
            ),
          ),
          const _EmergencyNotice(),
        ],
      ),
    );
  }
}

/// Puce de réponse rapide (#9005) : libellé + icône + clé de widget, pour
/// construire le jeu adapté au type d'interlocuteur dans `_quickRepliesFor`.
class _QuickReply {
  const _QuickReply({
    required this.key,
    required this.label,
    required this.icon,
  });

  final Key key;
  final String label;
  final IconData icon;
}

/// Élément affiché dans le fil : soit un message, soit un séparateur de jour
/// inséré devant le premier message d'une journée distincte (#5278).
sealed class _ThreadItem {
  const _ThreadItem();
}

class _MessageItem extends _ThreadItem {
  const _MessageItem(this.message);

  final Message message;
}

class _DaySeparator extends _ThreadItem {
  const _DaySeparator(this.day);

  final DateTime day;
}

/// Intercale un [_DaySeparator] devant le premier message de chaque journée
/// distincte (comparaison `NubiaDate.isSameDay`, heure locale — #3856).
/// [messages] est en ordre chronologique croissant (le plus ancien en index
/// 0), comme consommé par `ListView.builder(reverse: true)` (#4545).
List<_ThreadItem> _threadItemsFor(List<Message> messages) {
  final items = <_ThreadItem>[];
  DateTime? previousDay;
  for (final message in messages) {
    if (previousDay == null || !NubiaDate.isSameDay(previousDay, message.sentAt)) {
      items.add(_DaySeparator(message.sentAt));
      previousDay = message.sentAt;
    }
    items.add(_MessageItem(message));
  }
  return items;
}

/// Séparateur de jour du fil (#5278) : libellé centré, gris `n400`, poids
/// 600, ~11px, verbatim maquette design-v2 (point 3) — évite qu'un fil de
/// plusieurs mois soit « un mur indifférencié ».
class _DaySeparatorLabel extends StatelessWidget {
  const _DaySeparatorLabel({required this.day});

  final DateTime day;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: Text(
          NubiaDate.daySeparatorLabel(day),
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: tokens.textTertiary,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Mention obligatoire sous le composeur (#5284) : toute messagerie de santé
/// asynchrone doit rappeler qu'elle n'est pas un canal d'urgence, avec le
/// numéro à appeler — absence = risque, pas une omission de confort.
class _EmergencyNotice extends StatelessWidget {
  const _EmergencyNotice();

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Container(
      key: const Key('messaging_emergency_notice'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: tokens.borderSubtle)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, size: 16, color: tokens.textTertiary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              "Cette messagerie n'est pas un service d'urgence. En cas de "
              'douleur aiguë ou de saignement, appelez le cabinet au '
              '$_kEmergencyCabinetPhone ou le 15.',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: NubiaColors.n500,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.message});

  final Message message;

  @override
  Widget build(BuildContext context) {
    final isPatient = message.sender == MessageSender.patient;
    final isUrgent = message.urgency == MessageUrgency.urgent;
    final cs = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Align(
      alignment: isPatient ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.72,
        ),
        decoration: BoxDecoration(
          color: isUrgent
              ? tokens.dangerBg
              : isPatient
                  ? cs.primaryContainer
                  : cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(16),
          border:
              isUrgent ? Border.all(color: NubiaColors.dangerBorder) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isUrgent) ...[
              _UrgentBanner(color: tokens.dangerFg),
              const SizedBox(height: 6),
            ],
            if (!isPatient && (message.authorName ?? message.authorRole) != null) ...[
              Text(
                message.authorName ?? message.authorRole!,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: NubiaColors.brand700,
                ),
              ),
              const SizedBox(height: 2),
            ],
            Text(
              message.text ?? '',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color:
                        isPatient ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                  ),
            ),
            for (final attachment in message.attachments) ...[
              const SizedBox(height: 8),
              _AttachmentCard(attachment: attachment),
            ],
            const SizedBox(height: 4),
            _MessageMeta(
              time: _formatMessageTime(message.sentAt),
              isPatient: isPatient,
              read: message.readAt != null,
            ),
          ],
        ),
      ),
    );
  }
}

/// Bandeau d'urgence porté par la bulle (#5276), verbatim maquette design-v2
/// (point 2) : `MessageUrgency` ne doit pas exister uniquement dans la liste
/// (`_Trailing.urgent`) — sinon ouvrir la conversation fait disparaître le
/// signal qui a fait cliquer, et un message urgent ancien dans l'historique
/// n'est jamais signalé. Même teinte que `NubiaBadgeVariant.error`.
class _UrgentBanner extends StatelessWidget {
  const _UrgentBanner({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.priority_high, size: 13, color: color),
        const SizedBox(width: 2),
        Text(
          'URGENT',
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ],
    );
  }
}

/// Heure d'envoi au format `HH:MM` (#5277), toujours convertie via
/// `.toLocal()` avant de lire heure/minute — évite le piège UTC #3856
/// (le séparateur de jour couvrant déjà la date, la meta ne montre que
/// l'heure, contrairement à `NubiaDate.relative` qui bascule sur
/// `<jour> <mois>` au-delà du jour courant).
String _formatMessageTime(DateTime sentAt) {
  final local = sentAt.toLocal();
  final h = local.hour.toString().padLeft(2, '0');
  final m = local.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

/// Ligne meta en pied de bulle (#5277) : heure d'envoi ~10.5px, verbatim
/// maquette design-v2 (point 3). Sur une bulle patient lue (`readAt` non
/// nul), un accusé de lecture `done_all` accompagne l'heure ; sur une bulle
/// reçue, l'heure seule en gris `n400`.
class _MessageMeta extends StatelessWidget {
  const _MessageMeta({
    required this.time,
    required this.isPatient,
    required this.read,
  });

  final String time;
  final bool isPatient;
  final bool read;

  @override
  Widget build(BuildContext context) {
    final color = isPatient
        ? Theme.of(context)
            .colorScheme
            .onPrimaryContainer
            .withValues(alpha: 0.7)
        : NubiaColors.n400;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(time, style: TextStyle(fontSize: 10.5, color: color)),
        if (isPatient && read) ...[
          const SizedBox(width: 4),
          Icon(Icons.done_all, size: 13, color: color),
        ],
      ],
    );
  }
}

/// Carte pièce jointe cliquable liée au coffre documentaire (#5282) : icône +
/// titre + sous-ligne + chevron, tap → navigation vers le document dans la
/// feature `documents`. Tokens Nubia verbatim maquette design-v2 (point 6) :
/// fond `n50`, bordure `n200`, rayon 10px, icône émeraude.
class _AttachmentCard extends StatelessWidget {
  const _AttachmentCard({required this.attachment});

  final MessageAttachment attachment;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return InkWell(
      key: Key('messaging_attachment_${attachment.documentId}'),
      borderRadius: BorderRadius.circular(10),
      onTap: () => context
          .go('${AppRouter.documents}?id=${attachment.documentId}'),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: NubiaColors.n50,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: NubiaColors.n200),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _iconFor(attachment.category),
              size: 18,
              color: NubiaColors.brand600,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    attachment.title,
                    style: textTheme.labelMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (attachment.subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      attachment.subtitle!,
                      style:
                          textTheme.labelSmall?.copyWith(color: NubiaColors.n500),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right, size: 18, color: NubiaColors.n400),
          ],
        ),
      ),
    );
  }

  static IconData _iconFor(DocumentCategory category) {
    switch (category) {
      case DocumentCategory.quote:
        return Icons.request_quote_outlined;
      case DocumentCategory.invoice:
        return Icons.receipt_long_outlined;
      case DocumentCategory.prescription:
        return Icons.medication_outlined;
      case DocumentCategory.xray:
        return Icons.image_outlined;
      case DocumentCategory.cbct:
        return Icons.view_in_ar_outlined;
      case DocumentCategory.photo:
        return Icons.photo_camera_outlined;
      case DocumentCategory.report:
        return Icons.description_outlined;
      case DocumentCategory.consent:
        return Icons.verified_user_outlined;
      case DocumentCategory.instructions:
        return Icons.assignment_outlined;
      case DocumentCategory.certificate:
        return Icons.fact_check_outlined;
      case DocumentCategory.mutualCard:
      case DocumentCategory.vitalCard:
        return Icons.badge_outlined;
      case DocumentCategory.letter:
        return Icons.mail_outline;
      case DocumentCategory.dmsm:
        return Icons.medical_information_outlined;
      case DocumentCategory.implantPassport:
        return Icons.perm_identity_outlined;
      case DocumentCategory.other:
        return Icons.description_outlined;
    }
  }
}
