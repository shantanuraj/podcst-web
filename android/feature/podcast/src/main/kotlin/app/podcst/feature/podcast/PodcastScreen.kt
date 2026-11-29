package app.podcst.feature.podcast

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.runtime.derivedStateOf
import app.podcst.model.FeedFreshness
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.podcst.designsystem.Artwork
import app.podcst.designsystem.ArtworkTint
import app.podcst.designsystem.artworkTint
import app.podcst.designsystem.rememberArtworkTint
import app.podcst.designsystem.ButtonKind
import app.podcst.designsystem.ContentLayout
import app.podcst.designsystem.DatedEpisodeRow
import app.podcst.designsystem.EpisodeActions
import app.podcst.designsystem.Eyebrow
import app.podcst.designsystem.Format
import app.podcst.designsystem.LocalToaster
import app.podcst.designsystem.MenuEntry
import app.podcst.designsystem.Message
import app.podcst.designsystem.Podcst
import app.podcst.designsystem.PodcstButton
import app.podcst.designsystem.PodcstIcons
import app.podcst.model.EpisodeSort
import app.podcst.model.Podcast
import app.podcst.model.SortDirection
import kotlinx.coroutines.delay
import app.podcst.designsystem.R as DesignR

private enum class PodcastTab(val label: Int) { Episodes(R.string.tab_episodes), About(R.string.tab_about) }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PodcastScreen(
    state: PodcastScreenState,
    query: String,
    viewModel: PodcastViewModel,
    actions: EpisodeActions,
    onBack: () -> Unit,
    onShare: () -> Unit,
    onOpenPodcast: (Podcast) -> Unit,
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, viewModel) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> viewModel.resumeReads()
                Lifecycle.Event.ON_STOP -> viewModel.suspendReads()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); viewModel.suspendReads() }
    }
    val colors = Podcst.colors
    val list = rememberLazyListState()
    val tint = rememberArtworkTint(state.podcast.cover)
    var toolbarHeight by remember { mutableIntStateOf(0) }
    var headerHeight by remember { mutableIntStateOf(0) }
    val scroll = TopAppBarDefaults.pinnedScrollBehavior()
    val collapsed by remember { derivedStateOf { list.firstVisibleItemIndex > 0 } }
    var tab by rememberSaveable { mutableStateOf(PodcastTab.Episodes) }
    Column(
        Modifier.fillMaxSize().background(colors.paper)
            .artworkTint(
                tint,
                headerHeight = { headerHeight },
                toolbarHeight = { toolbarHeight },
                scrollOffset = { if (list.firstVisibleItemIndex == 0) list.firstVisibleItemScrollOffset else headerHeight },
            )
            .nestedScroll(scroll.nestedScrollConnection),
    ) {
        TopAppBar(
            modifier = Modifier.onSizeChanged { toolbarHeight = it.height },
            title = {
                AnimatedVisibility(collapsed, enter = fadeIn(), exit = fadeOut()) {
                    Text(state.podcast.title, style = Podcst.type.rowTitle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            },
            navigationIcon = {
                IconButton(onClick = onBack) { Icon(PodcstIcons.Back, stringResource(DesignR.string.back)) }
            },
            actions = {
                if (state.podcast.shareUrl != null) {
                    IconButton(onClick = onShare) { Icon(PodcstIcons.Share, stringResource(R.string.share_podcast)) }
                }
                Overflow(state, viewModel)
            },
            scrollBehavior = scroll,
            colors = TopAppBarDefaults.topAppBarColors(
                containerColor = Color.Transparent,
                scrolledContainerColor = Color.Transparent,
                titleContentColor = colors.ink,
                navigationIconContentColor = colors.ink,
                actionIconContentColor = colors.ink,
            ),
        )
        PullToRefreshBox(
            isRefreshing = state.load == LoadState.Refreshing,
            onRefresh = viewModel::refresh,
            modifier = Modifier.weight(1f).fillMaxWidth(),
        ) {
            BoxWithConstraints(Modifier.widthIn(max = 1120.dp).fillMaxSize().align(Alignment.TopCenter)) {
                val layout = ContentLayout(maxWidth - 40.dp, LocalDensity.current.fontScale)
                val sidebarWidth = (layout.supportingWidth + 20.dp).takeIf { layout.twoColumns }
                LazyColumn(Modifier.fillMaxSize(), state = list) {
                    item(key = "hero") { Hero(state, viewModel, actions, tint, layout, Modifier.onSizeChanged { headerHeight = it.height }) }
                    stickyHeader(key = "tabs") { Tabs(tab) { tab = it } }
                    when (tab) {
                        PodcastTab.Episodes -> episodes(state, query, viewModel, actions, layout.twoColumns, sidebarWidth, onOpenPodcast)
                        PodcastTab.About -> item(key = "about") { About(state) }
                    }
                }
            }
        }
    }
}

@Composable
private fun Overflow(state: PodcastScreenState, viewModel: PodcastViewModel) {
    var open by remember { mutableStateOf(false) }
    val uri = LocalUriHandler.current
    val website = webpage(state.podcast.link)
    Box {
        IconButton(onClick = { open = true }) { Icon(PodcstIcons.MoreVertical, stringResource(DesignR.string.more)) }
        DropdownMenu(open, onDismissRequest = { open = false }, shape = RoundedCornerShape(14.dp), containerColor = Podcst.colors.elevated) {
            MenuEntry(stringResource(R.string.refresh), null) { open = false; viewModel.refresh() }
            if (website != null) MenuEntry(stringResource(R.string.open_website), null, detail = website.host) { open = false; uri.openUri(website.url) }
        }
    }
}

@Composable
private fun Hero(state: PodcastScreenState, viewModel: PodcastViewModel, actions: EpisodeActions, tint: ArtworkTint, layout: ContentLayout, modifier: Modifier) {
    var expanded by rememberSaveable { mutableStateOf(false) }
    Column(modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(top = 12.dp, bottom = 24.dp)) {
        if (layout.twoColumns) {
            Row(horizontalArrangement = Arrangement.spacedBy(layout.gutter), verticalAlignment = Alignment.Top) {
                PodcastSummary(state, viewModel, actions, tint, Modifier.weight(1f))
                Column(Modifier.width(layout.supportingWidth), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    if (state.description.isNotEmpty()) {
                        PodcastDescription(state.description, expanded, { expanded = !expanded }, 7)
                        PodcastWebsite(state.podcast)
                    }
                }
            }
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(18.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.Bottom) {
                    Artwork(state.podcast.cover, 132.dp, corner = 16.dp, tint = tint)
                    PodcastIdentity(state, wide = false, Modifier.weight(1f).padding(bottom = 4.dp))
                }
                PodcastActions(state, viewModel, actions)
                if (state.description.isNotEmpty()) {
                    PodcastDescription(state.description, expanded, { expanded = !expanded }, 3)
                }
            }
        }
    }
}

@Composable
private fun PodcastSummary(state: PodcastScreenState, viewModel: PodcastViewModel, actions: EpisodeActions, tint: ArtworkTint, modifier: Modifier) {
    BoxWithConstraints(modifier) {
        val horizontal = maxWidth >= 520.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)
        Column(verticalArrangement = Arrangement.spacedBy(20.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(20.dp), verticalAlignment = Alignment.Top) {
                Artwork(state.podcast.cover, if (horizontal) 176.dp else 136.dp, corner = 16.dp, tint = tint)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(20.dp)) {
                    PodcastIdentity(state, wide = true)
                    if (horizontal) PodcastActions(state, viewModel, actions, Modifier.widthIn(max = 360.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)))
                }
            }
            if (!horizontal) PodcastActions(state, viewModel, actions, Modifier.widthIn(max = 360.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)))
        }
    }
}

@Composable
private fun PodcastWebsite(podcast: Podcast) {
    val website = webpage(podcast.link) ?: return
    val uri = LocalUriHandler.current
    Text(
        website.host,
        style = Podcst.type.label,
        color = Podcst.colors.accent,
        modifier = Modifier.clickable(role = Role.Button) { uri.openUri(website.url) }.padding(vertical = 8.dp),
    )
}

@Composable
private fun PodcastIdentity(state: PodcastScreenState, wide: Boolean, modifier: Modifier = Modifier) {
    val podcast = state.podcast
    val colors = Podcst.colors
    Column(modifier) {
        Text(
            podcast.title,
            style = if (wide) Podcst.type.largeTitle else Podcst.type.title.copy(fontSize = 30.sp),
            color = colors.ink,
            maxLines = if (LocalDensity.current.fontScale > 1.3f) Int.MAX_VALUE else 4,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.semantics { heading() },
        )
        if (podcast.author.isNotBlank()) {
            Text(podcast.author, style = Podcst.type.body, color = colors.secondary, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 6.dp))
        }
        state.updated?.let { Eyebrow(stringResource(R.string.updated, Format.date(it)), Modifier.padding(top = 8.dp)) }
    }
}

@Composable
private fun PodcastActions(state: PodcastScreenState, viewModel: PodcastViewModel, actions: EpisodeActions, modifier: Modifier = Modifier) {
    val toaster = LocalToaster.current
    val failure = stringResource(R.string.subscription_failed)
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val scale = LocalDensity.current.fontScale.coerceAtLeast(1f)
        val columns = if (maxWidth >= 280.dp * scale + 10.dp) 2 else 1
        FlowRow(maxItemsInEachRow = columns, horizontalArrangement = Arrangement.spacedBy(10.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            PodcstButton(
                stringResource(if (state.subscribed) R.string.subscribed else R.string.subscribe),
                onClick = { viewModel.toggleSubscription { toaster.show(failure, it.message) } },
                modifier = Modifier.weight(1f),
                kind = if (state.subscribed) ButtonKind.Outline else ButtonKind.Accent,
                icon = PodcstIcons.Check.takeIf { state.subscribed },
                iconTint = Podcst.colors.accent,
                height = 44.dp,
                corner = 22.dp,
                loading = state.subscribing,
            )
            PodcstButton(
                stringResource(R.string.play_latest),
                onClick = { state.latest?.let(actions::play) },
                modifier = Modifier.weight(1f),
                kind = ButtonKind.Outline,
                icon = PodcstIcons.Play,
                height = 44.dp,
                corner = 22.dp,
                enabled = state.latest != null,
            )
        }
    }
}

@Composable
private fun PodcastDescription(description: String, expanded: Boolean, onToggle: () -> Unit, lines: Int, modifier: Modifier = Modifier) {
    Text(
        description,
        style = Podcst.type.body,
        color = Podcst.colors.secondary,
        maxLines = if (expanded || LocalDensity.current.fontScale > 1.3f) Int.MAX_VALUE else lines,
        overflow = TextOverflow.Ellipsis,
        modifier = modifier
            .clickable(onClickLabel = stringResource(if (expanded) R.string.collapse_description else R.string.expand_description), onClick = onToggle)
            .animateContentSize(),
    )
}

@Composable
private fun Tabs(selected: PodcastTab, onSelect: (PodcastTab) -> Unit) {
    val colors = Podcst.colors
    Row(
        Modifier
            .fillMaxWidth()
            .background(colors.paper)
            .drawBehind { drawLine(colors.rule, Offset(0f, size.height), Offset(size.width, size.height), 1.dp.toPx()) }
            .padding(horizontal = 20.dp)
            .selectableGroup(),
        horizontalArrangement = Arrangement.spacedBy(24.dp),
    ) {
        PodcastTab.entries.forEach { tab ->
            val active = tab == selected
            Box(
                Modifier
                    .heightIn(min = 48.dp)
                    .selectable(active, role = Role.Tab, onClick = { onSelect(tab) })
                    .drawBehind { if (active) drawRect(colors.accent, Offset(0f, size.height - 3.dp.toPx()), size.copy(height = 3.dp.toPx())) },
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    stringResource(tab.label),
                    style = if (active) Podcst.type.label.copy(fontWeight = FontWeight.SemiBold) else Podcst.type.label,
                    color = if (active) colors.ink else colors.tertiary,
                )
            }
        }
    }
}

private fun LazyListScope.episodes(
    state: PodcastScreenState,
    query: String,
    viewModel: PodcastViewModel,
    actions: EpisodeActions,
    wide: Boolean,
    sidebarWidth: Dp?,
    onOpenPodcast: (Podcast) -> Unit,
) {
    val related = state.related.takeIf { sidebarWidth != null }.orEmpty()
    val loadingLabel = when {
        state.episodes.isNotEmpty() || state.pageFailed || state.episodeNotice == EpisodeNotice.Unavailable -> null
        state.episodeNotice == EpisodeNotice.Preparing -> R.string.episodes_preparing
        state.loadingMore || state.load in listOf(LoadState.Loading, LoadState.Refreshing) -> R.string.episodes_loading
        else -> null
    }
    item(key = "episodes-header") {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
            Box(Modifier.weight(1f)) { EpisodesHeader(state, query, viewModel) }
            if (sidebarWidth != null) {
                Box(Modifier.width(sidebarWidth)) {
                    if (related.isNotEmpty()) {
                        Text(
                            stringResource(R.string.listeners_also_follow),
                            style = Podcst.type.rowTitle,
                            color = Podcst.colors.ink,
                            modifier = Modifier.padding(end = 20.dp).padding(bottom = 18.dp).semantics { heading() },
                        )
                    }
                }
            }
        }
    }
    items(
        count = maxOf(state.episodes.size, related.size, if (loadingLabel != null) 4 else 1),
        key = { index -> state.episodes.getOrNull(index)?.identity?.value ?: if (loadingLabel != null && index < 4) "loading-$index" else if (index == 0) "empty" else "related-$index" },
        contentType = { "episode" },
    ) { index ->
        Row(Modifier.fillMaxWidth().animateItem(), verticalAlignment = Alignment.Top) {
            Box(Modifier.weight(1f)) {
                val episode = state.episodes.getOrNull(index)
                if (episode != null) DatedEpisodeRow(state.marks.row(episode), actions, showDescription = wide)
                else if (loadingLabel != null && index < 4) EpisodeSkeleton(index, wide, loadingLabel.takeIf { index == 0 })
                else if (index == 0) EmptyEpisodes(state, query, viewModel::retry)
            }
            if (sidebarWidth != null) {
                Box(Modifier.width(sidebarWidth)) {
                    RelatedPodcast(related.getOrNull(index), onOpenPodcast)
                }
            }
        }
    }
    if (state.episodes.isNotEmpty() && (state.hasMore || state.loadingMore || state.pageFailed)) {
        item(key = "episode-pagination") {
            EpisodePagination(state, viewModel)
        }
    }
}

@Composable
private fun EpisodePagination(state: PodcastScreenState, viewModel: PodcastViewModel) {
    val now by produceState(System.currentTimeMillis(), state.retryAt) {
        delay((state.retryAt - System.currentTimeMillis()).coerceAtLeast(0))
        value = System.currentTimeMillis()
    }
    LaunchedEffect(state.episodes.size, state.hasMore) {
        if (state.hasMore && !state.pageFailed) viewModel.loadMore()
    }
    when {
        state.loadingMore -> Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
            CircularProgressIndicator(Modifier.size(24.dp), color = Podcst.colors.accent, strokeWidth = 2.dp)
        }
        state.pageFailed -> Message(
            stringResource(R.string.more_episodes_unavailable),
            action = stringResource(DesignR.string.retry).takeIf { now >= state.retryAt },
            onAction = { if (state.hasMore) viewModel.loadMore() else viewModel.retry() },
        )
        state.hasMore -> Message(stringResource(R.string.more_episodes), action = stringResource(R.string.load_more), onAction = viewModel::loadMore)
    }
}

@Composable
private fun RelatedPodcast(podcast: Podcast?, onOpen: (Podcast) -> Unit) {
    val artworkSize = 52.dp
    val verticalPadding = 12.dp
    val textSpacing = 4.dp
    val titleLines = 2
    val textHeight = with(LocalDensity.current) {
        Podcst.type.compactTitle.lineHeight.toDp() * titleLines + Podcst.type.meta.lineHeight.toDp()
    } + textSpacing
    Box(Modifier.fillMaxWidth().heightIn(min = maxOf(artworkSize, textHeight) + verticalPadding * 2)) {
        if (podcast != null) {
            Row(
                Modifier.fillMaxWidth().clickable(role = Role.Button) { onOpen(podcast) }.padding(end = 20.dp).padding(vertical = verticalPadding),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Artwork(podcast.cover, artworkSize, corner = 8.dp)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(textSpacing)) {
                    Text(podcast.title, style = Podcst.type.compactTitle, color = Podcst.colors.ink, maxLines = titleLines, overflow = TextOverflow.Ellipsis)
                    if (podcast.author.isNotBlank()) Text(podcast.author, style = Podcst.type.meta, color = Podcst.colors.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

@Composable
private fun EmptyEpisodes(state: PodcastScreenState, query: String, onRetry: () -> Unit) {
    when {
        state.pageFailed -> EpisodeUnavailable(state, onRetry)
        state.episodeNotice == EpisodeNotice.Unavailable -> EpisodeUnavailable(state, onRetry)
        query.isNotBlank() -> Message(stringResource(R.string.no_matches, query.trim()))
        state.episodes.isEmpty() && state.load == LoadState.Loaded && state.podcast.freshness?.content != FeedFreshness.Content.missing -> Message(stringResource(R.string.no_episodes))
    }
}

@Composable
private fun EpisodeSkeleton(index: Int, showDescription: Boolean, labelResource: Int?) {
    val colors = Podcst.colors
    val label = labelResource?.let { stringResource(it) }
    Row(
        Modifier.fillMaxWidth()
            .clearAndSetSemantics {
                if (label != null) {
                    contentDescription = label
                    liveRegion = LiveRegionMode.Polite
                    progressBarRangeInfo = ProgressBarRangeInfo.Indeterminate
                }
            }
            .drawBehind { drawLine(colors.rule, Offset(0f, size.height), Offset(size.width, size.height), 1.dp.toPx()) }
            .padding(horizontal = 20.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Column(Modifier.width(40.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
            SkeletonBlock(Modifier.width(24.dp).height(8.dp))
            SkeletonBlock(Modifier.width(24.dp).height(22.dp))
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            SkeletonBlock(Modifier.fillMaxWidth(if (index % 2 == 0) 0.9f else 0.75f).height(14.dp))
            SkeletonBlock(Modifier.fillMaxWidth(if (index % 2 == 0) 0.6f else 0.85f).height(14.dp))
            if (showDescription) SkeletonBlock(Modifier.fillMaxWidth().height(10.dp))
            SkeletonBlock(Modifier.width(64.dp).height(9.dp))
        }
        Box(Modifier.size(34.dp).background(colors.inkTint, CircleShape))
    }
}

@Composable
private fun SkeletonBlock(modifier: Modifier) {
    Box(modifier.background(Podcst.colors.inkTint, RoundedCornerShape(3.dp)))
}

@Composable
private fun EpisodesHeader(state: PodcastScreenState, query: String, viewModel: PodcastViewModel) {
    val colors = Podcst.colors
    var open by remember { mutableStateOf(false) }
    val sortLabel = stringResource(R.string.sort_episodes)
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val wide = maxWidth >= 840.dp && LocalDensity.current.fontScale <= 1.3f
        val filterable = state.count > FILTER_THRESHOLD || query.isNotEmpty()
        Column {
            Row(
                Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, top = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(pluralStringResource(R.plurals.episode_count, state.count, state.count), style = Podcst.type.caption, color = colors.tertiary, modifier = Modifier.weight(1f))
                if (wide && filterable) FilterField(query, viewModel::filter, Modifier.width(280.dp))
                if (state.load == LoadState.Loading && state.episodes.isNotEmpty()) CircularProgressIndicator(Modifier.size(14.dp), color = colors.tertiary, strokeWidth = 1.5.dp)
                Box {
                    Row(
                        Modifier
                            .heightIn(min = 48.dp)
                            .clickable(onClickLabel = sortLabel, role = Role.DropdownList) { open = true }
                            .padding(horizontal = 12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Icon(PodcstIcons.Sort, null, Modifier.size(16.dp), tint = colors.secondary)
                        Text(stringResource(state.order.label), style = Podcst.type.caption, color = colors.secondary)
                    }
                    DropdownMenu(open, onDismissRequest = { open = false }, shape = RoundedCornerShape(14.dp), containerColor = colors.elevated) {
                        if (state.canFilterUnplayed) MenuEntry(stringResource(R.string.unplayed_only), PodcstIcons.Check.takeIf { state.unplayed }, tint = colors.accent, emphasized = state.unplayed) {
                            open = false
                            viewModel.unplayed()
                        }
                        EpisodeOrder.all.forEach { order ->
                            val chosen = order == state.order
                            MenuEntry(stringResource(order.label), PodcstIcons.Check.takeIf { chosen }, tint = colors.accent, emphasized = chosen) {
                                open = false
                                viewModel.order(order)
                            }
                        }
                    }
                }
            }
            if (!wide && filterable) FilterField(query, viewModel::filter)
        }
    }
}

@Composable
private fun FilterField(query: String, onQuery: (String) -> Unit, modifier: Modifier = Modifier) {
    val colors = Podcst.colors
    val shape = RoundedCornerShape(12.dp)
    val placeholder = stringResource(R.string.filter_episodes)
    BasicTextField(
        value = query,
        onValueChange = onQuery,
        singleLine = true,
        textStyle = Podcst.type.body.copy(color = colors.ink),
        cursorBrush = SolidColor(colors.accent),
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 20.dp, vertical = 8.dp)
            .semantics { contentDescription = placeholder },
        decorationBox = { field ->
            Row(
                Modifier.heightIn(min = 44.dp).background(colors.surface, shape).border(1.dp, colors.rule, shape).padding(start = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(PodcstIcons.Search, null, Modifier.size(16.dp), tint = colors.tertiary)
                Box(Modifier.weight(1f)) {
                    if (query.isEmpty()) Text(placeholder, style = Podcst.type.body, color = colors.muted)
                    field()
                }
                if (query.isNotEmpty()) {
                    IconButton(onClick = { onQuery("") }) { Icon(PodcstIcons.Close, stringResource(R.string.clear_filter), Modifier.size(16.dp), tint = colors.tertiary) }
                } else {
                    Spacer(Modifier.size(12.dp))
                }
            }
        },
    )
}

@Composable
private fun EpisodeUnavailable(state: PodcastScreenState, onRetry: () -> Unit) {
    val retryAt = maxOf(state.podcast.freshness?.retryAtMs ?: 0, state.retryAt)
    val now by produceState(System.currentTimeMillis(), retryAt) {
        delay((retryAt - System.currentTimeMillis()).coerceAtLeast(0))
        value = System.currentTimeMillis()
    }
    Message(
        stringResource(R.string.episodes_unavailable),
        action = stringResource(DesignR.string.retry).takeIf { state.canRetryEpisodes(now) },
        onAction = onRetry,
    )
}

@Composable
private fun About(state: PodcastScreenState) {
    val colors = Podcst.colors
    val podcast = state.podcast
    val uri = LocalUriHandler.current
    val website = webpage(podcast.link)
    Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().padding(horizontal = 20.dp, vertical = 20.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
        if (state.description.isNotEmpty()) Text(state.description, style = Podcst.type.notes, color = colors.secondary)
        Column {
            if (website != null) {
                Fact(stringResource(R.string.website)) {
                    Text(
                        website.host,
                        style = Podcst.type.label,
                        color = colors.accent,
                        modifier = Modifier.clickable(role = Role.Button) { uri.openUri(website.url) }.padding(vertical = 4.dp),
                    )
                }
            }
            Fact(stringResource(R.string.episodes)) { Text("${state.count}", style = Podcst.type.label, color = colors.ink) }
            Fact(stringResource(R.string.content)) {
                Text(stringResource(if (podcast.explicit) R.string.explicit else R.string.clean), style = Podcst.type.label, color = colors.ink)
            }
        }
    }
}

@Composable
private fun Fact(label: String, value: @Composable () -> Unit) {
    val rule = Podcst.colors.rule
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 52.dp)
            .drawBehind { drawLine(rule, Offset(0f, size.height), Offset(size.width, size.height), 1.dp.toPx()) },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Eyebrow(label)
        value()
    }
}

private val EpisodeOrder.label: Int
    get() = when (sort) {
        EpisodeSort.Published -> if (direction == SortDirection.Descending) R.string.newest_first else R.string.oldest_first
        EpisodeSort.Title -> if (direction == SortDirection.Ascending) R.string.title_ascending else R.string.title_descending
        EpisodeSort.Duration -> if (direction == SortDirection.Descending) R.string.longest_first else R.string.shortest_first
    }

private const val FILTER_THRESHOLD = 10
